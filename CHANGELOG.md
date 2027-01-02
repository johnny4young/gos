# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- `gos list --supported` filters remote or locally `--installed` Go versions to stable releases within Go's two security-supported `major.minor` release lines, composing with `--minor` and `--json`. With `--installed`, it reuses a fresh local feed cache offline and otherwise fetches the default `go.dev` feed (failing closed with exit `3` when offline or unparseable); an installed minor newer than the cache refreshes it, and stays listed when offline.
- Optional Claude Code plugin and reusable agent skill in `skills/gos/SKILL.md` (`.claude-plugin/marketplace.json`) teaching coding agents to inspect, run, and switch Go versions with an installed `gos` (no hook, no pre-approved permissions).
- `docs/MIGRATION.md`, a guide for switching from a manual `/usr/local/go`, Homebrew, `gvm`, `asdf`, `mise` or `actions/setup-go`; the issue templates and support checklist now cover BSD, the GitHub Action and `gos status`.
- `gos doctor` now reports inactive side-by-side Go toolchains past end of life (`inactive-support` check), offline from cached release metadata. The warning keeps the exit code, marks the project pin and the rollback target, and names one other version to remove.
- GitHub Action (`action.yml`) now warns when a `go X.Y.Z` directive in `go.mod` or `go.work` keeps the job on an older patch of a supported minor, adds the opt-in `latest-patch` input (default `false`) to install the newest patch of that minor without affecting `go-version`, `toolchain`, `.go-version`, or `.tool-versions` pins, and exposes the `patch-behind` output (`true`, `false`, or `unknown`).
- `gos check --json` now includes `latest_patch` and `patch_behind` from the go.dev default feed (`null` when no Go is active or the feed lists no stable release of the active minor), and `gos use --print --json` now includes `directive` (`"go"`, `"toolchain"`, or `null`).
- `--json` output for `gos latest`, `gos install`, `gos use`, and `gos rollback` (leading or trailing flag), emitting a single `docs/schema/activation.schema.json` document on stdout (`action`, `changed`, `previous_version`, `version`, `install_dir`) while routing human progress to stderr and closing the JSON stdout fd across `go version` probes. `gos rollback --dry-run --json` exits `2` and points to `gos status --json`.
- CLI commands (`install`, `use`, `pin`, `run`, `each`, `bisect`, `platforms`, `which`, `verify`, `uninstall`), `.go-version`, `.tool-versions`, and the GitHub Action `go-version` input now accept SemVer pre-release spellings (`1.28.0-rc.1`, `1.28-rc.1`, `1.28.0-rc1`, `1.28.0-beta.2`, with or without a leading `go`) and normalize them to Go's canonical spelling (`1.28rc1`, `1.28beta2`); `go.mod` and `go.work` keep Go's own version syntax, and rejected pre-release spellings passed to `gos use` (such as `1.22.1-rc.1`) now exit `2` as invalid versions instead of being treated as missing directories.
- `GOS_AUTO_SWITCH=0` pauses the `gos env --auto` hook (Bash, Zsh, and Fish): at the next prompt the hook removes its injected project version from `PATH` so `gos use <version>` applies inside a pinned project, and stops running until `GOS_AUTO_SWITCH` is unset or set to `1`. `gos status` reports when auto-switching is paused (and adds `auto_switch_paused` to `gos status --json`).
- GitHub Action (`action.yml`) inputs `verify-sumdb` and `require-sumdb-signature` and output `sumdb-signature` (`verified`, `unchecked`, or `skipped`), running sumdb verification once during install instead of duplicating it in `verify: 'true'` (including with ambient `GOS_VERIFY=sumdb`) and verifying already-installed toolchains before exposing runner paths.
- `gos env --direnv` prints a `use_gos` helper for direnv: save it as `~/.config/direnv/lib/gos.sh` and add `use gos` to a project's `.envrc` to put its installed Go on `PATH`, offline and without the prompt hook.

### Changed

- Failed or unavailable `sudo` when taking a mutation lock or creating its parent directory now reports a single actionable error naming both `GOS_HOME="$HOME/.gos"` and running from an interactive terminal, with error class `"permission"` (added to `docs/schema/error.schema.json`) and exit code `6` (previously exit `1`; still non-zero, so only scripts comparing strictly against `1` are affected).
- Updated the draft WinGet manifest schema (`packaging/winget/johnny4young.gos.yaml`) from `1.6.0` to `1.28.0` and added `python`, `unzip`, and `github-cli` to the draft AUR `optdepends` (`packaging/aur/PKGBUILD`, `packaging/aur/.SRCINFO`).
- Pinned Centinela (pull request triage) bumped from 1.14.0 to 1.16.2, which applies the monthly spending cap for automatic AI reviews.

### Fixed

- A go.dev feed response with no releases, such as a captive portal page, is no longer written to the feed cache, so commands recover as soon as the network does instead of reusing it for `GOS_FEED_TTL`; a feed cache file that cannot be read is skipped without a `cat` error.
- `gos which` and `gos status` now classify an active `go` binary under `GOS_VERSIONS_DIR` (such as one selected by `gos env --auto`, direnv or `GOS_HOME`), or one reached through a symlink to the versions directory or to the `go` in `GOS_INSTALL_DIR`, as managed (`"managed":true` / `"source":"managed"` / `(managed)`), and `gos which`, `gos status`, and `gos doctor` no longer treat external `go` binaries as managed when `GOS_INSTALL_DIR` or `GOS_VERSIONS_DIR` is invalid (such as `/`).
- **Security:** `GOS_VERIFY=sumdb` no longer lets `~/.netrc` reach `sum.golang.org`, its alias `sum.golang.google.cn`, or `proxy.golang.org` when `GOS_SUMDB_URL` or `GOS_GOPROXY_URL` spells them another way (case, port, path, trailing dot, curl glob, or Unicode look-alike); an internationalized host now needs its punycode name to use `~/.netrc`. `sum.golang.org` written with another case, port, path, or trailing dot also no longer counts as a custom database in the no-`python3` notices.
- **Security:** `GOS_DOWNLOAD_MIRROR` with a query, fragment, whitespace or control byte is now rejected before an archive is requested (exit `2`) without printing the URL, multiple trailing slashes are stripped, and `gos doctor` (text and `--json`) hides the configured mirror. A `user:password@` in the URL is still accepted, and `curl` no longer expands `[]{}` in URLs, which made it print a mirror URL and its password when they did not balance.
- On Windows, `install`, `verify` and `platforms` no longer keep the CRLF line endings of native `jq.exe` or `python3`, which caused false checksum mismatches, and a `null` or mistyped go.dev feed field is skipped instead of crashing a feed query or printing `null` or `None`.
- **Security:** On hosts without `curl`, `gos` and `install.sh` now run `wget` with `-e netrc=off` for every download except overridden `GOS_SUMDB_URL` and `GOS_GOPROXY_URL` endpoints, matching `curl`, so `~/.netrc` credentials are no longer offered to `go.dev`, `dl.google.com`, `GOS_DOWNLOAD_MIRROR` or GitHub. A private `GOS_DOWNLOAD_MIRROR` that relied on `~/.netrc` under `wget` now fails with exit `3`, as it already did with `curl` unless `~/.curlrc` enables netrc.
- 32-bit ARM (`armv6l`) installs, `gos verify` and `gos install --from-file` now work on FreeBSD, OpenBSD and NetBSD (and with the Windows builds Go published): gos asks for go.dev's `<os>-arm` archives instead of `<os>-armv6l` names that do not exist.
- Two `gos` processes started at the same moment can no longer both hold the install, versions, self-update or partial-download lock on systems whose `mkdir` reports success to both, such as Ubuntu 26.04 with uutils coreutils.
- `gos prune` and `gos self-uninstall` no longer delete a `.partial` that an install has just started to write, which made that install fail with "could not snapshot downloaded archive". A `gos` that was interrupted or crashed while taking a download lock no longer stops later installs from resuming that download, and `gos self-uninstall --dry-run` no longer lists downloads in use as removable. `gos prune` reports a download in use on stderr.
- A command no longer fails with "could not create gos lock" and exit 1 when another `gos` takes and releases the lock while it is being created; it tries again.
- Offline support-window lookups (`gos status`, `gos current`, and `gos doctor`) now use a fresh `feed-all.json` cache when it is newer than `feed-default.json`, instead of an older or stale window.
- `gos self-update` and `gos self-verify` now handle `gh`'s Sigstore cache as `install.sh` does: root and `HOME`-less runs use a temporary cache, so `sudo gos self-update` leaves no root-owned files under the user's `HOME`, and other runs retry with a temporary cache when their own cannot load the trust root; a retry that cannot reach GitHub keeps that failure, in `install.sh` too.
- Non-root `install.sh` runs now verify the release attestation with the caller's `gh` Sigstore cache first instead of starting with a cold temporary cache on every install, falling back to an isolated temporary cache when the caller's cache cannot load Sigstore's trust root; root runs still isolate the cache so `sudo` never writes root-owned files into the user's `HOME`, and so do runs without `HOME`, where `gh` would write to a shared temporary directory and the current one.
- **Security:** `install.ps1` now refuses a redirect to a non-HTTPS URL, which Windows PowerShell followed, and a download that ends early, as `install.sh` already does.
- **Security:** `scripts/update-homebrew-tap.sh` now keeps `StrictHostKeyChecking=yes` by falling back to GitHub's pinned SSH host keys when `api.github.com/meta` is unreachable (removing the `accept-new` fallback), and skips with a warning instead of downgrading the Homebrew tap when an older release is republished.
- **Security:** As root, `gos self-update`, `gos self-verify`, `gos verify` and `install.sh` now download to a directory only root can change, as `gos install` already did. They warn when they use `/tmp` instead of `TMPDIR`, or when `/tmp` itself is open to other accounts, and say which `TMPDIR` helps when `gh` cannot open the download.

### Performance

- `gos platforms` reads the small default go.dev downloads feed first (about 23 KB, and enough to resolve the latest version) and downloads the 2.3 MB `include=all` feed only for a release the small one does not list; a fresh full cache still answers when there is no default one. A feed response with no releases now exits `3` instead of reporting that the version has no platforms.
- Commands that take a mutation lock no longer fork `sed` to read its metadata, and resolve the host name once however many locks they take or how long they wait for one.

## [1.14.0] - 2026-12-25

### Added

- `GOS_LOCK_WAIT` environment variable (non-negative integer seconds, default `0` = fail-fast) to let mutating commands wait for each locally held mutation lock (per lock, not per command) before failing with exit `5` (useful for parallel CI matrices sharing `GOS_VERSIONS_DIR`; stale and foreign-host locks still fail fast, and `gos doctor` reports `lock-wait`).
- **Security:** The release `install.sh` and `install.ps1` now verify the build attestation of the `gos` they download when `gh` is available: a failed verification aborts and keeps any existing `gos`, and an unavailable one prints a warning. `GOS_REQUIRE_ATTESTATION=1` makes it mandatory, also for a local `install.ps1 -PackagePath` package, and refuses unpinned installers from `main`. The README and `SECURITY.md` show how to verify an installer before running it.
- `GOS_REQUIRE_SUMDB_SIGNATURE=1` makes `GOS_VERIFY=sumdb` exit `4` when `python3` is missing or does not work, instead of continuing without checking the sumdb signature. `gos verify` prints whether the signature was checked and, with `--json`, reports it as `"sumdb_signature"`; `gos doctor` reports a `python3` it cannot use.
- `gos status` and `gos doctor` now report the root-only `*.gos-staging.<pid>` directories that a killed protected install, or one whose `sudo rm -rf` failed, leaves next to its target (a full Go tree each), and `gos prune --rollback` and `gos self-uninstall --all` remove them. A directory that a gos lock may still cover is shown as in use and never removed; one that gos cannot remove stays, with a warning, and does not make the command fail. The JSON output adds `orphaned_staging` (`gos status`) and `orphaned_staging_found` / `orphaned_staging_removed` (`gos prune`).

### Changed

- **Security:** `GOS_VERIFY=sumdb` now checks, with `python3`, that `sum.golang.org` signed the response (Ed25519) and that the record is in the signed tree; it used to trust any hash the server sent. A `GOS_SUMDB_URL` database signed with its own key, or a mirror that does not serve `/tile/`, now fails with exit `4`: point it at `sum.golang.org` or a full mirror, or unset `GOS_VERIFY`. Without `python3`, `gos` says that the signature was not checked.
- **Security:** `gos self-update` and `gos self-verify` now treat a `gh` that cannot load Sigstore's trust root as a failed verification with every `gh` version; some versions only got a warning, even for a tampered file. A connection to GitHub that drops mid-request now counts as unavailable instead of failed.
- **Security:** Release builds now attach Sigstore attestation bundles (`gos-assets.sigstore.json` and `checksums.txt.sigstore.json`) as GitHub Release assets and publish via draft-then-publish for GitHub Immutable Releases compatibility, CodeQL static analysis (`actions`, `python`, `ruby`) runs on pushes, pull requests, and weekly schedules, and `.github/workflows/release.yml` now opens pull requests (CI starts once a maintainer approves it) for `version-bump` and `update-aur` instead of pushing directly to protected `main`.
- `gos rollback` and `gos prune --rollback` now validate `GOS_VERSIONS_DIR` before mutating files or locks (exit `2` on invalid paths), while cache-only `gos prune` continues to run without failing on an unrelated invalid `GOS_VERSIONS_DIR`.
- Mutation locks now record both `pid` and `host`, verify ownership (`pid` and `host`) before releasing so a process never deletes a replacement lock acquired by another process, and classify foreign-host locks as `"unknown"` instead of `"stale"` (added `"unknown"` to `lock.state` and `versions_lock.state` in `docs/schema/status.schema.json`; `gos status`, `gos doctor`, and lock errors no longer suggest `rm -rf` on locks owned by another host).

### Fixed

- Installing or verifying Go no longer fails with "contains unsafe or unexpected path" when the locale is `C` or unset, as in most Debian containers, cron jobs and some SSH sessions: `tar` quotes the non-ASCII file name in the official archives there, and `gos` read the quote as a path separator.
- `--json` output now escapes C1, bidirectional and line separator characters in every locale; in a `C` locale they reached the terminal as they were.
- `gos-windows.zip` is now stored uncompressed (a larger download), so its checksum no longer depends on the compression tool or the Git line-ending settings of the machine that builds it.
- `gos prune --rollback` no longer stops after the first orphaned backup, reporting success, when `sudo` reads standard input.
- **Security:** `gos` now rejects a `.tar.gz` archive with a setuid or setgid file or directory (exit `4`), in every install and when `gos verify` reads the archive; `gos verify` does not check the modes of the installed files. A repackaged `--from-file` archive could leave such a file, owned by root, in an install run as root. Official Go archives have none; to fix your own package, run `chmod -R a-s go` before archiving it. Installs owned by root also clear those bits, including the setgid that directories inherit from their parent, and so does the repair command that `gos` prints. To clear them in a tree that an earlier version installed, run `sudo find /usr/local/go ! -type l -exec chmod a-s {} +`.
- **Security:** `gos` now rejects hard links in `.tar.gz` archives with BusyBox `tar` too (Alpine). It used to miss them there, so installing a repackaged archive as root could link to a file outside the install and change its permissions.
- A bare minor such as `1.26` now selects its newest installed patch when several are installed: the `gos env --auto` hook, `run`, `each` and `gos use 1.26` said it was not installed or ambiguous. `gos status`, `gos doctor`, `gos verify` and `gos which` resolve it the same way, and an installed rc or beta is used only when no stable patch is available. An installed release with exactly that name, such as `go1.20`, comes first, so `gos use 1.20` activates it instead of downloading a newer patch. `gos use` never picks an rc or beta for a bare minor, and without a version it still installs the newest published patch. `gos uninstall` still refuses to choose between several matches.
- `gos self-update` no longer replaces a script that a system package manager owns (`/usr/bin`, `/usr/share`, `/nix`, Chocolatey or WinGet) or that a git checkout in a parent directory tracks; it stops before downloading and says how to update instead. If you copied `gos` to `/usr/bin` by hand, remove it and run the installer with `GOS_BIN_DIR=/usr/local/bin`. `gos check` suggests the update command that fits the install, and `gos self-uninstall` also leaves Chocolatey and WinGet scripts alone.
- `gos latest`, `gos install`, `gos use`, and `gos rollback` now warn on stderr when your shell will not run the Go they activated, because `go` is not in `PATH`, another `go` comes first, or the `gos env --auto` hook keeps the project's pin, and print the `PATH` line to add when that fixes it. With the hook loaded, the warning describes the next prompt, so in a script started from that shell it can be missing or not apply. Runs under `sudo` or GitHub Actions do not warn. `gos` and `gos check` now say when Go is installed but not in `PATH`. The `path-order` check of `gos doctor` accepts a link to the active Go and the version selected by the hook, as long as the active Go comes next in `PATH`.
- `gos env --fish` now moves the managed Go to the front when `PATH` already lists it behind another Go, as `gos env` does for Bash and Zsh. Put that line before the `gos env --auto --fish` line.
- **Security:** Terminal escape sequences, line breaks or bidirectional controls in a project's version files or directory names, an argument, the active Go path or a lock file can no longer change colors, set the window title or forge output lines in the messages of `gos`; they are shown as `?`. A version `gos` does not accept is now reported as invalid, with its file, by `gos`, `gos status`, `gos use` and `gos run --`, and `gos` and `gos status` no longer say "none found" for a file they cannot read a version from; `gos status --json` reports `"project":null`, and `1.24.3|text` is no longer read as `1.24.3`. An invalid UTF-8 byte in `go.mod` or `go.work`, such as a Latin-1 comment, no longer hides the Go version on macOS.
- The `gos env --auto` hook no longer resets `$?`, so a Bash `PROMPT_COMMAND` sees the exit status of the last command, without triggering `errexit` or `ERR` traps.
- Go installed under a path that needs `sudo`, such as the default `/usr/local/go` or a protected `GOS_VERSIONS_DIR`, is now owned by root and readable by every account, as with a manual `sudo tar` install; it used to stay owned by the user, with permissions that depended on their umask. `gos doctor` warns when an existing Go directory, `bin` or `bin/go` under a root-owned parent belongs to another account or is writable by group or others, and prints the command to fix it, so some existing installs will show a new warning. Tools that write into that `GOROOT`, such as `go install std`, now need `sudo`. Without root, installs under `GOS_HOME` or any other user-writable directory stay owned by the user.
- Go installed by running `gos` itself as root, such as `sudo gos install` or in a container, is now owned by root and readable by every account, whoever owns the target's parent directory; it used to keep the owner and permissions stored in the archive, so a repackaged `--from-file` archive could leave the installed Go writable by another account. A restrictive root umask no longer keeps such an install, or the parent directories created for it, private. As root, `gos install` now extracts in `/tmp`, with a warning, when `TMPDIR` is missing or another account can replace it, and no longer writes temporary error output there, which let that account make root empty any file. Updating such an install in a user's own directory as that user may need `sudo`.
- **Security:** `gos rollback`, and `gos install`, `gos use` or `gos latest` with a version that is already installed, now give that same warning on stderr, with the repair command, for the Go they activate; they used to activate it silently. Exit status and stdout do not change.
- Interrupting an install while the new Go is copied from another filesystem, such as a `/tmp` in memory, now restores the previous Go and removes the partial copy; it left the partial copy in place and the previous Go only in its `.gos-backup.<pid>` directory.
- A second `Ctrl-C`, `kill` or closed terminal while `gos` cleans up no longer interrupts the cleanup, which could leave a stale lock that blocked the next install.
- A `gos` command no longer fails with "stale gos lock found" or "the lock has no pid recorded", and `gos status`/`gos doctor` no longer report a stale lock, when another `gos` releases its lock while it is being checked.
- Interrupting (`Ctrl-C` or `kill`) a side-by-side version replacement that needs `sudo` now restores the previous version on Bash 5; the restore was reported as failed and left the version only in its `.gos-backup.<pid>` directory.
- Commands that need `sudo` no longer leave their own lock behind, or create directories the user cannot read, when root's umask is `027` or `077`. A lock that cannot be read is now reported as `"unreadable"` by `gos status` (added to `lock.state` and `versions_lock.state` in `docs/schema/status.schema.json`), `gos doctor`, and lock errors, without calling `sudo` or suggesting `rm -rf`. If an earlier run left a parent directory the user cannot enter, an install stops before locking it and names the directory.
- Rerunning the `Release` workflow no longer discards manual commits on `release/vX.Y.Z` or `chore/aur-vX.Y.Z`: it stops and lists them. For the release branch, the new `overwrite_release_branch` input discards them.
- The `Release` workflow rejects a pushed `vX.Y.Z` tag that does not point at the merge commit of its `release/vX.Y.Z` pull request, so later changes cannot ship outside that version's notes, and stops before publishing if the tag has moved or been deleted since validation. Tagging a fix merged after that pull request now needs an annotated tag with a `Release-Recovery: <merge-sha>` trailer, and its note in the `[X.Y.Z]` section with none left under `[Unreleased]`.
- A pushed release tag no longer blocks unrelated pull requests until the `chore/aur-vX.Y.Z` PR merges; the non-required `AUR Sync` CI check reports an AUR package that lags the latest published release.
- Switching to an installed version or rolling back against a read-only `GOS_VERSIONS_DIR` (where the versions lock is skipped) now re-checks the symlink target after activation and exits `1` with an actionable error if a concurrent privileged removal left the install slot dangling or incomplete.
- Concurrent mutations from distinct `GOS_INSTALL_DIR` roots sharing one `GOS_VERSIONS_DIR` no longer race: in side-by-side mode, mutating commands now acquire `${GOS_INSTALL_DIR}.gos-lock` followed by `$GOS_VERSIONS_DIR/.gos-lock` (fail-fast exit `5` / `"code":"lock"` with immediate rollback of the first lock on contention and reverse-order release). The versions lock lives inside the tree, so symlinked or bind-mounted paths to it on one host share one lock, a read-only parent needs no sudo, and switching to an installed version in a tree the user cannot write skips it; stale detection is per host, so sharing a tree across containers or hosts is not supported. `gos status` reports `Versions lock:` in text output and a separate `versions_lock` object in `--json` (the `lock` field keeps meaning the install lock), and `gos doctor` emits a `versions-lock` check.
- Side-by-side version replacement now disarms replacement-backup restoration immediately after post-activation `go version` validation passes (and after the rename commits for non-activating installs), closing a `TERM` window where an interruption during rollback rotation or backup cleanup could revert a newly validated version tree; pre-commit replacement failures now restore synchronously without letting a failed restore abort trap cleanup or leak armed state across `gos each`/`gos bisect` iterations, and a restore that still fails keeps the mutation lock until the EXIT trap retries it.
- `gos rollback` now degrades post-validation rollback-slot rotation failures to warnings (preserving the validated rollback and displaced backup path) instead of aborting with a nonzero exit code.
- Interrupted side-by-side replacement backups (`$GOS_VERSIONS_DIR/go<version>.gos-backup.<pid>`) and invalid directories under `GOS_VERSIONS_DIR` are now excluded from `gos list --installed` (including `--json`), `gos uninstall --inactive`, and `gos self-uninstall --all` version discovery, and replacement backups are now reported by `gos status`/`gos doctor` and cleaned by `gos prune --rollback` (probing each backup's own version directory, which must also have `VERSION`, `src` and `pkg`) and `gos self-uninstall --all` with per-path privilege escalation.
- `gos each` and `gos bisect` now take the minimum Go version from the applicable `go.work`, as `go` does, and from the nearest `go.mod` only without a workspace: Go 1.21+ versions below it are skipped instead of failing, so `gos each` exits `0` when the other versions pass, and messages name the file. Neither file counts with `GO111MODULE=off`. `gos bisect` also skips versions in between that are below the minimum, whatever architecture they are installed for, and rejects such a `--bad`, instead of counting them as bad and naming a false first bad version.

## [1.13.0] - 2026-12-15

### Added

- GitHub Action outputs `go-path` (`GOPATH`), `go-mod-cache` (`GOMODCACHE`), `go-cache` (`GOCACHE`, empty when `GOCACHE=off`), `go-env-version` (`GOVERSION`), and `go-toolchain` (`GOTOOLCHAIN` setting from `go env`), published after installation and reused by `cache-go` without duplicating cache path resolution. A failing `go env` query leaves its output empty with a `::warning::`; only `cache-go: 'true'` fails the job on a failed or empty `GOMODCACHE`/`GOCACHE`, and multi-line values always fail it.
- Project version resolution (`gos use`, `gos use --print`, `gos run --`, `gos status`, `gos doctor`, the GitHub Action, and the Bash/Zsh/Fish `gos env --auto` hooks) now supports `go.work` workspaces and `GOWORK` (`off`, `auto`, or an explicit workspace file path), using the newer of the `toolchain` and `go` directives and giving `go.work` precedence over child `go.mod` files while keeping closer or same-directory `.go-version` and `.tool-versions` pins highest. When `GOWORK` names a workspace file that provides a version, only pins at or below the nearest `go.mod` win over it or, without a `go.mod`, only pins in the current directory. Workspaces that previously resolved a child module's `go.mod` now match `go`'s workspace toolchain; set `GOWORK=off` to opt out.
- `gos doctor` (text and `--json`) now reports the resolved project manifest and version when invoked inside a project or workspace, and warns when an explicit `GOWORK` path is not readable.
- End-of-life Go release warnings across `gos doctor`, `gos status`, `gos current`, `gos check`, and the GitHub Action (`action.yml`): any Go minor older than the two newest stable release lines on go.dev is flagged as no longer receiving security patches. Offline commands (`doctor`, `status`, `current`) consult only cached discovery feed metadata and report `"supported": null` when unavailable without touching the network; a feed cached longer than `GOS_FEED_TTL` can still flag end of life but never confirms support. Added `"supported": true | false | null` to `status --json`, `current --json`, and `check --json` (and their JSON Schemas in `docs/schema/`; strict schema consumers should update their pinned schemas), plus `fail-on-unsupported` input and `supported` output in `action.yml`.
- `GOS_REQUIRE_ATTESTATION=1` to require GitHub release build attestation verification (failing closed with exit `4` when `gh` is missing or unauthenticated) during `gos self-update` and `gos self-verify`.
- `GOS_ARCH` environment variable to explicitly override the target Go architecture (`amd64`, `arm64`, `386`, `armv6l`, `ppc64le`, `ppc64`, `s390x`, `riscv64`, `loong64`), rejecting unsupported values with exit code `2`. When it differs from the architecture of an installed version, `gos install`, `gos use`, and `gos latest` replace that version, while `gos run`, `gos each`, and `gos bisect` leave it untouched and exit `2` before running any command, naming the `GOS_ARCH=<arch> gos install <version>` that replaces it.
- Optional independent toolchain verification against the Go checksum database (`GOS_VERIFY=sumdb`): verifies `golang.org/toolchain@v0.0.1-go<version>.<os>-<arch>` via `sum.golang.org` and `proxy.golang.org` (overridable with `GOS_SUMDB_URL` and `GOS_GOPROXY_URL`, unaffected by `GOS_DOWNLOAD_MIRROR`) by computing Go's `dirhash` `h1:` digest over the pre-inspected module zip (capped at Go's 500 MiB module limit) and comparing every file byte for byte against the staged or installed tree before activation and during `gos verify`. `gos verify --json` now includes a `"sumdb"` field (`"verified"`, `"failed"`, or `"skipped"`) and, on failure, a `"sumdb_error"` reason. `gos doctor` reports invalid sumdb settings under a new `verify-policy` check. Credentials inside either URL are rejected with exit `2`; private endpoints read them from `~/.netrc`.

### Changed

- **Security:** `gos self-update` now verifies the downloaded `gos.sh` release build attestation via `gh attestation verify` pinned to `--signer-workflow johnny4young/gos/.github/workflows/release.yml` and GitHub-hosted runners (shared with `gos self-verify`) after checksum verification and before replacing the running script. An explicit verification failure always aborts with exit `4`; when `gh` is unavailable or unauthenticated, `gos self-update` warns by default and aborts with exit `4` when `GOS_REQUIRE_ATTESTATION=1`.

### Fixed

- A `go.mod` whose `toolchain` line is older than its `go` line now resolves to the `go` line, as `go` does, instead of a Go version that refuses the module.
- `gos each` and `gos bisect` now default to `GOTOOLCHAIN=local` (configurable via `--toolchain <local/inherit>`) so Go 1.21+'s `go.env` `GOTOOLCHAIN=auto` does not silently download and run a different Go version than the one being tested. When `--toolchain` is omitted and the caller explicitly exported a non-local `GOTOOLCHAIN`, `each` and `bisect` honor it with a one-time warning on stderr. Under effective `local` policy, Go 1.21+ versions strictly lower than the nearest `go.mod` `go` directive (ignoring `toolchain`) are skipped cleanly (`each` reports them as skipped and exits `1` if every requested version is skipped; `bisect` stops with an error when `--good` is below it; Go 1.20 and older still run because they treat the line as advisory). `gos run` keeps the caller's `GOTOOLCHAIN` unchanged.
- `gos doctor` now probes the managed `go` with `go env GOTOOLCHAIN` when `GOTOOLCHAIN` is unset in the environment, emitting a warning when `go.env` or `go env -w` sets an overriding value such as `auto` or `path` and showing how to set `GOTOOLCHAIN=local`.
- macOS minimum version requirements for Go toolchains are now enforced on `darwin` using a memoized `sw_vers -productVersion` probe (for example, Go 1.27+ requires macOS 13, Go 1.25–1.26 requires macOS 12, Go 1.23–1.24 requires macOS 11, and Go 1.21–1.22 requires macOS 10.15). `gos install` fails before downloading with exit `2` when the host macOS is too old unless `GOS_ALLOW_UNSUPPORTED_OS=1` is set (which warns and proceeds), while toolchains that are already installed stay usable; `gos latest`, `gos latest --pre`, `gos install latest`, and `gos check` skip unsupported newer releases and select the newest compatible release with a stderr notice; and `gos doctor` reports the detected macOS version and warns if the active Go requires a newer macOS release.
- Windows installs no longer fail with "failed to list zip archive entries" when the first zip tool gos finds cannot read the archive, as on GitHub's December 2026 Windows runner image. gos now tries unzip, the `tar` on `PATH` (in Git Bash that is GNU tar, which does not read zip), Windows' own `System32\tar.exe` and PowerShell in turn, and names the tools it tried when none works.
- On Apple Silicon Macs running a terminal under Rosetta 2 (`uname -m` = `x86_64` with `sysctl.proc_translated=1`), `gos` now selects native `darwin/arm64` archives instead of `darwin/amd64` unless `GOS_ARCH` overrides it. On any Apple Silicon Mac, Go releases before 1.16, which have no `darwin/arm64` build, install as `darwin/amd64`, and `gos install --from-file` accepts an archive named `go<version>.darwin-amd64.tar.gz`; `gos each` and `gos bisect` warn on stderr when a run would mix both architectures. `gos doctor` reports Rosetta translation and `GOS_ARCH` overrides in its `platform` check and warns (`go-arch`) when the active managed Go is `darwin/amd64` on Apple Silicon. An installed `amd64` Go is kept until reinstalled with `GOS_ARCH=arm64`, set `GOS_ARCH=amd64` to keep installing `amd64`, and `gos verify` checks an install against the architecture it was built for, even when `GOS_ARCH` names another one.
- Reinstalling the active version in side-by-side mode no longer replaces an existing rollback with a link to that same version, which left `gos rollback` with nothing to restore.

## [1.12.0] - 2026-11-29

### Added

- `GOS_HOME` single-knob side-by-side configuration on Unix (e.g. `export GOS_HOME="$HOME/.gos"` derives `GOS_INSTALL_DIR`, `GOS_VERSIONS_DIR`, and `GOS_CACHE_DIR` unless individually overridden).
- `gos self-uninstall [--dry-run] [--all]` to safely preview and remove gos cache, completions, and script (plus managed Go installations with `--all`) without touching unrelated files, Homebrew formulas, or git checkouts.
- `gos latest --pre` (and `gos install --pre latest`) to install the newest Go release including pre-releases (`rc`/`beta`).
- `gos bisect --good <v1> --bad <v2> [--pre] [--] <command...>` to binary-search Go releases in side-by-side mode and pinpoint the first version where a command fails (supporting exit `125` skips).
- GitHub Action opt-in `cache-go` and `cache-dependency-path` inputs to cache `GOMODCACHE` and `GOCACHE`, and replaced JSON scraping in `action.yml` version resolution with plain `gos list --minor`.
- Reproducible isolated benchmark script (`scripts/bench.bash`) and a `Performance` section in `README.md`.
- `gos use [version or path]` now accepts explicit versions (such as `gos use 1.25.0` or `gos use latest`) in addition to project directories, and `gos install latest` delegates to the latest stable Go release.
- Every subcommand now accepts `--help` and `-h` (printing its usage without taking locks or touching the network), and `gos -v` is accepted alongside `-V`/`--version`.
- Bare `gos` highlights when the project manifest differs from the active Go and suggests `gos use`.

### Changed

- **Security:** Archive checksum verification is now fail-closed by default (exit `4`) when checksum metadata or a local SHA-256 tool is unavailable, including offline `gos install --from-file` without `--sha256`. Set `GOS_ALLOW_UNVERIFIED=1` to explicitly override (cannot be combined with `GOS_REQUIRE_CHECKSUM` and never applies to mirrors, `gos verify`, or `gos self-update`).
- Added BSD SHA-256 support (`sha256 -q` on FreeBSD/OpenBSD/DragonFly and `cksum -a sha256 -q` on NetBSD) across `gos`, `gos verify`, and `install.sh`, and detected BusyBox/minimal `wget` lacking strict TLS flags with an actionable error.
- Hardened archive extraction and self-replacement: pre-inspect `.tar.gz` and `.zip` entries (including PowerShell `Expand-Archive`) against path traversal, absolute paths, and escaping symlinks; stage `install.sh` and `gos self-update` replacements in the destination directory for atomic same-filesystem renames with explicit `0755` permissions.
- `gos run` and `gos each` now restore caller shell options (`errexit`, `nounset`, `pipefail`) before `exec` when `SHELLOPTS` was exported, scan past leading flags for environment snapshotting, and fall back to `export -p` when `compgen -e` is unavailable.
- Reduced local command latency across `gos current`, `gos status`, `gos status --json`, `gos __project-version`, and side-by-side switches by making OS detection lazy and removing avoidable subprocesses in Go version parsing, JSON escaping, `.go-version` trimming, cache byte counting, and file-operation stderr capture.
- When the initial `go.dev` feed request fails during a direct install, `gos` now fails fast with one summarized network error and cause instead of issuing redundant follow-up requests to `go.dev`.
- Generated `gos help`'s `--json` command list dynamically (adding `verify` and `self-verify`) and aligned `README.md`, `docs/ARCHITECTURE.md`, and `SECURITY.md` with current behavior.

### Fixed

- `gos env --auto` (Bash, Zsh, and Fish) no longer clobbers `PATH` additions made inside a project (`venv`, `nvm`, `direnv`, custom exports): it removes only the injected `GOS_AUTO_BIN` entry instead of restoring a stale full-`PATH` snapshot.
- `gos env --auto` no longer exports `PROMPT_COMMAND` into child Bash shells, preserves Bash 5.1+ array `PROMPT_COMMAND` entries, avoids touching `PROMPT_COMMAND` in Zsh, filters `go.mod` snapshots to `go`/`toolchain` lines to eliminate quadratic prompt lag in large modules, and detects in-directory manifest edits in Fish via `fish_prompt`.
- Concurrent `gos install` runs targeting different `GOS_INSTALL_DIR` roots while sharing `GOS_CACHE_DIR` now guard the shared `.partial` file with a per-archive lock and fall back to private staging when contested, preventing cross-process checksum corruption; `gos prune` reclaims stale `.partial.lock` directories.
- `gos install` and `gos latest` now validate arguments before taking the mutation lock, so invalid flags or missing arguments return exit `2` without blocking on a lock or prompting for `sudo`.
- `gos doctor` clears inherited `GOROOT` and closes stdin for its Go version probe, matching other identity checks. A stale Go root no longer misdiagnoses a healthy runtime, and diagnostic probes leave caller input untouched.
- Install, switching to an installed version, and rollback reject empty or malformed `go version` output even when the binary exits successfully, restoring the previous installation instead of reporting success. Valid prerelease, vendor, development, and Windows CRLF output remain supported.
- `gos current`, the already-installed check, `gos prune --rollback` and other version probes apply the same check, so a managed Go with malformed output is reinstalled instead of skipped, and its crash-recovery copies are kept.

## [1.11.1] - 2026-10-14

### Fixed

- Install, rollback, and local-archive activation probes clear inherited `GOROOT` and close stdin, preventing a stale environment from rejecting a healthy tree or consuming caller input. Rollback refuses an occupied recovery slot before changing either installation.
- `gos each` parses version lists without filename expansion and rejects empty/malformed entries before any install or child command; an empty matrix can no longer report success.
- `run` and `each` restore exported caller values shadowed by internal Bash locals before executing the child, retaining the existing PATH/GOROOT policy and process/argument semantics. GOS-owned configuration/state namespaces are excluded so interruptions cannot re-import caller-supplied cleanup paths.
- Project resolution skips `.tool-versions` files that only pin other languages, preserving `go.mod` and parent Go pins. Bash/Zsh auto-switching tracks both the unrelated manifest and the selected Go manifest so edits in the same directory invalidate the prompt cache. Incomplete explicit Go entries still fail closed, and the first `go`/`golang` entry decides (a bare entry no longer lets a later line win). `.tool-versions` fields are no longer pathname-expanded, so `golang *` cannot select a version from file names in the working directory.
- Output and error messages that gos captures from file operations (with or without a privilege-escalation retry) keep their trailing newline when replayed, so the next progress or error line is no longer glued onto the command's last line (for example `...: Permission deniedError: ...`).
- `doctor` marks a Go executable that fails or returns malformed version output as a problem, exits nonzero, and suggests checking PATH or repairing that runtime. Local stable, prerelease, and development toolchains remain supported without automatic toolchain downloads.
- Pruning crash-recovery backups requires the active Go to successfully report its local version, rather than only having executable mode. Broken active installs retain those recovery copies, including in dry-run reports. Go version probes ignore a stale exported `GOROOT` and no longer inherit gos's own input.
- Windows uninstall validates ownership, removes only known installed files, and preserves unrelated contents instead of recursively deleting the target directory. Existing installations without a receipt remain supported, with their ambiguous `LICENSE` left in place.
- Windows installs stage replacements on the destination filesystem and restore previous files on publication failure. Failed fresh installs remove partial payloads; failed restoration keeps recovery files and reports their location.
- Windows PATH edits refresh a stale process even when the registry already contains gos, remove process entries on uninstall, and preserve registry value types and unrelated entries. Tests use registry substitutes and a disposable native Windows key.
- Installs hash and extract the same private archive snapshot, including cache hits and resumable downloads, so concurrent cache replacement cannot change the bytes installed after verification. Cache publication is atomic, preserves existing entries on copy failure, and avoids writing through cache symlinks or non-regular partial paths.
- PowerShell `-PackagePath` installs also hash and extract a private archive snapshot. Replacing the original ZIP after hashing cannot change the installed payload; failed or corrupted snapshot copies preserve the previous installation and clean temporary files.
- Local PowerShell validation passes filenames to a temporary parser script with `-File`; `-Command` previously treated them as executable code instead of parser arguments. The gate checks every file without running installer bodies and rejects syntax errors before functional tests.
- Version probes, activation and rollback checks, and GitHub Action outputs identify the bundled Go with `GOTOOLCHAIN=local`. Project toolchain directives and caller overrides no longer trigger downloads, mask an outdated install, or choose the wrong reference archive for `gos verify`; `run` and `each` retain the caller's setting for child commands.
- `use`, `use --print`, and `run --` name a project manifest that exists but declares no Go version (an empty `.go-version`, a `go.mod` without a `go` directive, or an incomplete `.tool-versions` Go entry) instead of reporting that no `.go-version` or `go.mod` was found.
- Taking the mutation lock no longer prints bash's own `Permission denied` line when the lock directory belongs to root (the sudo escalation gos takes under a protected parent such as `/usr/local`). The `2>/dev/null` meant to silence the failed pid write sat after the redirection it was guarding, so bash reported the failure on the stderr still in effect; the write is now brace-grouped, and the sudo fallback that records the pid is unchanged. `gos completions <shell> --install` had the same ordering on an unwritable target and now prints only its own error.

### Changed

- CI cancels superseded runs of the same pull request while retaining separate PRs, all OS/shell jobs, and existing canary/release serialization. Pushes to main are grouped per commit and never cancelled, so every merged commit keeps a complete CI result.
- Test reports distinguish skipped assertions as partial coverage rather than fully passed suites: every environment-dependent skip (JSON parsers, shells, PTY, symlinks, mode bits, tags, root) is recorded, partial suites are named in the run output and the CI job summary, and `scripts/run-tests.bash --fail-on-partial` makes them fail. The protected-parent install cases skip explicitly as root. Every CI smoke OS explicitly requires a JSON assertion parser.
- The portable test runner can write opt-in per-suite durations and machine-readable outcome/source/interpreter metadata; CI retains those observations without changing its wave scheduler or pass criteria.
- `run` and `each` share one user-command execution helper, retaining their existing process, argument, environment, and exit-status behavior. Regression tests cover process replacement and per-version isolation.
- Pinned GitHub Actions dependencies bumped by Dependabot: `actions/attest` 4.2.1 to 4.2.2, `softprops/action-gh-release` 3.0.2 to 3.0.3, `actions/upload-artifact` 7.0.1 to 7.0.2, `actions/download-artifact` 8.0.1 to 8.0.2, and `github/codeql-action/upload-sarif`.

## [1.11.0] - 2026-09-06

### Added

- A GitHub Action in this repository: `uses: johnny4young/gos@v1` installs the Go version a project requests (or an explicit `go-version`), verified against go.dev through the tagged `gos.sh` itself, caches the archive with `actions/cache`, optionally runs `gos verify`, and puts `go` and `gos` on `PATH`. CI exercises it on ubuntu, macos, and windows runners, and the release workflow moves the `v1` tag to each stable release.
- The README shows the nightly canary badge next to the CI badge.
- `gos verify [version]` re-verifies an installed Go tree against the official release: the archive for that version is obtained through the same trust path as an install (cache or download, checksum from the go.dev feed), extracted to a temporary directory, and every file it ships is compared byte for byte with the installed copy. Modified or missing files are listed and exit `4`; `--json` prints one report document. In side-by-side mode any installed version can be verified.
- `gos self-verify` hashes the running script and compares it with the `checksums.txt` published for its own release tag, then, when the GitHub CLI is available and authenticated, runs `gh attestation verify` against `johnny4young/gos`. A mismatch or a failed attestation exits `4`; a missing, unsupported, or unauthenticated `gh` only reports the attestation as unavailable.
- JSON Schemas for every `--json` output live in `docs/schema/` (one per command plus the error document, indexed by `docs/schema/README.md`); `tests/json-schema.bash` validates the real output of each command against its schema.
- `gos install <version> --from-file <archive> [--sha256 <hex>]` installs from a local Go archive for air-gapped hosts. The digest is verified against `--sha256` when given (no network at all), otherwise against the go.dev feed; without either, the install follows `GOS_REQUIRE_CHECKSUM`. Verified archives are copied into the cache. Completions offer both flags.
- `gos doctor` reports applicable HTTPS proxy variable names without exposing credentials; downloader-specific selection and exclusions are documented in the README.

### Fixed

- The composite action normalizes native Windows installation paths, installs the PowerShell/cmd launcher alongside Bash, exports matching GOROOT/cache paths, and rejects malformed versions or multiline runner-output inputs. CI covers a spaced custom root and native Windows shells.
- OS detection is initialized in the parent shell so repeated command substitutions reuse it. Bulk tree verification rejects malformed/missing hash output, keeps option-looking file names literal, and is tested with real hashers and a bounded process count.

- Local archives are snapshotted before hashing, checked against the requested Go version/platform before caching, and can repair already-installed versions without skipping an explicit digest. Failed side-by-side replacements restore the previous tree.
- Verification fails closed on hashing or file-enumeration errors, preserves newline-bearing paths in JSON, and uses private archive snapshots/downloads without touching concurrent installs' cache entries or resumable partials. Windows local-archive validation accepts CRLF version output.
- gos version schemas reject noncanonical suffixes; strict-schema consumers must pin schemas matching their gos release.

### Changed

- The changelog guard and the fallback note generator ignore the release workflow's post-tag `chore(aur)` bump commit, so `main` no longer fails `tests/changelog.bash` right after every release.

## [1.10.0] - 2026-09-06

### Added

- Classified exit codes: `2` for invalid arguments or configuration, `3` for a failed download or feed fetch, `4` for a checksum or release that could not be verified, `5` when another gos holds the mutation lock; `1` stays the generic failure. With `--json` a failed command now prints one `{"error":{"code":...,"message":...}}` document on stdout instead of leaving it empty. Documented in `gos help`, the man page, and the README.
- `gos --version` and `gos -V` print the gos version like `gos version`.
- `docs/ARCHITECTURE.md` maps `gos.sh`, the command manifest and its generated surfaces, the install transaction and its crash-recovery trap, the trust boundaries, the on-disk state, and the bash 3.2 rules; CONTRIBUTING and the README point to it.

### Fixed

- Command-surface synchronization rejects failed or empty target discovery before writing; regression tests exercise restoration of every target's bytes and modes after a real partial write, independently of render preflight failures.

- PowerShell installs reject invalid checksum policies and unverified `main` payloads in strict mode; Chocolatey Git detection tolerates missing installation roots. Native regressions cover checksum enforcement and custom-directory uninstall from a fresh shell. Release package updates explicitly handle skipped manual-only ancestors, and PowerShell analyzer invocation errors fail CI.

- Classified failures now survive all list output modes; doctor probes keep a single report, missing operands return usage errors, and lock creation failures remain generic. Trailing JSON flags are honored even for early argument/configuration failures without consuming child command flags. Bare status includes a Project line when no manifest exists.

- Crash-residue enumeration preserves complete paths, including spaces, glob characters, backslashes and newline suffixes: `status`/`doctor` count each backup once, and `prune --rollback` cannot split a backup path into unrelated removal targets.
- `run` completions offer bare `--` for project mode in all three shells; Fish and Zsh delegate the nested command and its arguments correctly with or without an explicit version/separator. Fish no longer treats nested command arguments as gos subcommands.
- Help, argument-error usage, command metadata, README and man page share effective JSON option usage, including the conditional `use --print --json` form. Feed parser selection is initialized in the parent shell so subsequent queries reuse it.

- `gos rollback` is now crash-safe like `gos install`: an interrupt between moving the active Go aside and moving the rollback into place used to leave the machine with no Go at all, because rollback never armed the EXIT trap that restores the displaced installation. The trap also stays armed when a post-activation restore fails midway, instead of being disarmed right after the failed attempt.
- The `gos env --auto` hook and `gos status` now resolve a bare minor from `go.mod` (`go 1.24`) against the installed versions, offline: with `go1.24.3` installed the hook switches to it instead of printing `go1.24 is not installed` on every directory change, and `status` reports `satisfied by active go1.24.3` instead of `differs from active`. `gos status --json` gains a `project.resolved` field.
- `gos.cmd` (the Windows shim) and `install.ps1` now look for Git for Windows' `bash.exe` in its install locations first and never accept the WSL launcher in `System32`, which `where bash.exe` returned first on machines with WSL enabled and which cannot run a Windows path. Missing Windows environment roots are tolerated, custom Git paths are quoted, and the shim's error goes to stderr so it cannot corrupt `--json` output.
- `install.sh` now refuses a download that is not a parseable gos script (empty, or a captive-portal/proxy page answered with HTTP 200), bounds the whole transfer with `--max-time`, reports a failed download with a next step instead of raw curl output, and normalizes a trailing slash in `GOS_BIN_DIR` so the "add gos to your PATH" hint is not printed for a directory already on `PATH`. `install.ps1` bounds and retries its download the same way.
- Side-by-side installs no longer escalate to `sudo` for the versions tree just because `GOS_INSTALL_DIR` needs it (and vice versa): the escalation decision now follows the path being written, so a root-owned `/usr/local/go` next to a user-owned `GOS_VERSIONS_DIR` no longer leaves root-owned version directories under `$HOME` or prompts for a password it does not need.
- A present-but-broken SHA256 tool (for example a `shasum` missing a Perl module) is now reported through the normal "no SHA256 tool output" path instead of aborting `gos install`/`gos self-update` silently under `set -e`.
- The `jq` checksum and platform lookups tolerate feed entries without a `files` array instead of aborting on the first one, which turned a present checksum into "not found" and forced a needless `include=all` download.
- `gos install` no longer promises "Resuming download" on wget-only hosts, where `wget -O` restarts the file; and `gos doctor`'s hash probe uses an explicit `mktemp` template so strict BSD `mktemp` implementations no longer produce a false "no working SHA256 tool".
- A rollback slot left as a dangling symlink (its side-by-side version was uninstalled) is reported consistently: `gos status` shows `Rollback: broken link -> …` with a `gos prune --rollback` hint (and `rollback_available:false` plus a new `rollback_state` field in `--json`), and `gos rollback`/`rollback --dry-run` explain the stale link instead of claiming no rollback exists.
- `gos self-update` now takes a lock keyed to the resolved gos script path, so two concurrent updates cannot race on the final rename even when their shells use different `GOS_INSTALL_DIR` values.
- A verified `.partial` download that can be neither renamed nor copied into the cache (disk full) is now extracted once and discarded with a warning, instead of being left behind to be "resumed" on every later install.
- JSON output escapes every control character (`\u00XX`), not only newline, carriage return, and tab, so a symlink target or PATH entry containing one can no longer produce an invalid document.
- `GOS_CACHE_DIR` is normalized and validated like `GOS_INSTALL_DIR` and `GOS_VERSIONS_DIR` (safe absolute path, no system roots, `.`/`..` components, or control characters) before any command that touches the cache, and `gos doctor` gains a `cache-dir` check.
- Fish completion offers `--json` for `gos use` like the Bash and Zsh completions already did.
- `gos run` and `gos each` keep the command's stdout clean when they install a missing version on demand: every install progress line now goes to stderr there, so `gos run 1.24 go env GOPATH > out` no longer mixes "Downloading…" into the file.
- A lock directory whose pid file is missing (the escalated write can fail) is reported as held with an unknown pid instead of "stale", so nobody is told to `rm -rf` a live lock; a lock held by another user's process (where `kill -0` fails with EPERM) is recognized as held too.
- A leading `--json` is accepted only by the commands with a JSON contract; `gos --json install` and `gos --json run …` now fail with "does not support --json" instead of silently disabling color and progress and printing human text.
- `gos platforms` works again on hosts that have `python3` but no `jq`: the python3 feed parser contained a syntax error, so every such host reported "no supported platforms found".

### Performance

- `gos install 1.24` (a bare minor) and the `gos run`/`gos each` fast paths now resolve the minor from the on-disk discovery feed cache instead of downloading the multi-megabyte `include=all` feed on every run. Checksums still come from a fresh feed fetch: a memoized feed that came from disk is re-downloaded before any checksum lookup, so the cache can only ever influence discovery.
- Version validation, path-depth checks, the project-manifest directory walk, and the feed TTL parse no longer fork `grep`, `tr`/`wc`, `dirname`, or `sed`; `gos status` and the auto-switch hook's `gos __project-version` each drop roughly 10-20 ms of process spawning per run.
- The `gos env --auto` hook no longer spawns a `gos` process on every prompt: a pure-shell manifest snapshot re-evaluates only when the directory, nearest manifest, or installed versions change (or while the project's version is still missing, so the switch happens right after `gos use`).

### Security

- Downloads can no longer hang forever on a server that accepts the connection and then stalls: feed and metadata fetches carry a total `--max-time`, archive downloads abort when the transfer drops below 1 KB/s for 30 s, and the wget path enforces the same TLS 1.2 floor curl already had.

### Changed

- New test coverage for migrating a flat install into side-by-side mode, ambiguous bare-minor uninstalls, `run --json`, `each --` without a version list, and an uncreatable `completions --install` directory.
- The seven command-surface generators are now one `scripts/sync-command-surfaces.bash` driven by a declarative target table: every surface is rendered in memory first, `--check` reports all stale files at once, and the write transaction snapshots exactly the files the table names (`--targets`). No generated file changes.
- Windows: `uninstall.ps1` removes the directory it lives in, so a `GOS_HOME` install is removable from a fresh shell; the Chocolatey package warns when Git Bash is missing (the WSL launcher does not count); `install.ps1` honours `GOS_REQUIRE_CHECKSUM=1`/`feed` and refuses an unverifiable local package like `install.sh` does.
- Release automation: an `update-aur` job commits the bumped `PKGBUILD`/`.SRCINFO` to `main` after each release (publishing to the AUR stays a maintainer step), and the Homebrew update fails instead of silently skipping when the tap deploy key is missing on the canonical repository. CI gains a pinned `actionlint` job and a PSScriptAnalyzer (error severity) step on Windows.
- Every environment variable gos, `install.sh`, and `install.ps1` read now lives in one manifest inside `gos.sh` (`gos __env`), which generates the README configuration table and the man page ENVIRONMENT section; the README gains the previously undocumented `GOS_HOME`, `GOS_WINDOWS_PACKAGE_PATH`, `GOS_WINDOWS_PACKAGE_SHA256`, `NO_COLOR`, `TERM`, and XDG variables, a Troubleshooting section, and an Uninstallation section that also covers the Go installs, cache, and completion files gos manages. SECURITY.md shows how to verify the release attestations with `gh attestation verify`.
- `gos` with no arguments now prints a three-line status (active Go, the project's requested version, and where to go next) instead of the full help; `gos help` is unchanged. Scripts that relied on the bare command printing help should call `gos help`.
- `gos help` groups the commands (Install & switch, Project, Inspect, Maintain, Meta); the manifest, and therefore the README table, the man page, and the completion lists, follow that order.
- Shell completions: `gos pin` and `gos platforms` now complete versions, `gos run`/`gos each` complete the version slot, then command names, then files instead of offering Go versions for every word, and fish keeps offering commands after a leading `--json`. The test suite now checks that every flag in a command's usage is offered by all three shells.
- Argument errors print the usage line from the command manifest (the same text as `gos help <command>`, with `[--json]` appended where supported), and `gos platforms`/`gos which` reject unknown options instead of treating them as a version.
- Internal consolidation with no behavior change: one feed parser cascade (`_gos_feed_query`), one download argument builder (`_gos_http_get`), shared helpers for side-by-side checks, bare minors, crash residue, colour gating, and version splitting, a dispatcher preflight table, and locks taken after argument parsing; the top of `gos.sh` carries a section map.
- The AUR package tracks the release again (it shipped 1.9.0 still pointing at 1.8.0): `scripts/update-aur.bash <version>` rewrites `PKGBUILD` and `.SRCINFO` from the release tarball digest, `tests/packaging.bash` fails when `pkgver` and `GOS_VERSION` disagree, and RELEASING.md gains the post-release step.
- Test suites are discovered and run by `scripts/run-tests.bash` (every tracked `tests/*.bash`, per-OS rules in each suite's `# gos-suite:` header, parallel waves), so adding a suite is adding a file; `validate-local` and CI use it. The 3,100-line `tests/features.bash` is split into ten themed suites over a shared `tests/lib-features.bash`. New suites cover the wget download branch (never exercised before), a host without curl or wget, the side-by-side-link warning in flat mode, and property checks on version ordering.
- The test harness now runs discovery and install cases against jq only, python3 only, and no feed parser at all; CI requires both optional parsers so every parser branch is exercised there, while local runs clearly report unavailable parser cases. A TTY test whose runner breaks now fails the suite instead of reporting a skipped branch (two TTY blocks had never actually run).
- Every GitHub Actions job now sets `timeout-minutes`, the release smoke matrix no longer cancels the other platforms when one fails, ShellCheck is installed from a pinned release like shfmt, CI checks every tracked file for whitespace errors and conflict markers, and the Bash syntax gate derives its file list from `git ls-files`.
- The nightly canary opens (or updates) a `canary`-labelled tracking issue when it fails instead of relying on the default workflow e-mail.
- `scripts/validate-local.bash --strict` fails when an optional tool that CI runs (shellcheck, shfmt, zsh, fish, pwsh) is missing locally.

## [1.9.0] - 2026-07-20

### Added

- Add `gos rollback --dry-run` to preview the swap (which version would become active and which would become the new rollback) without switching anything; the preview neither takes nor is blocked by the mutation lock.
- `gos doctor` now reports crash residue and the mutation lock, matching `gos status`: orphaned backups and a stale lock are warnings with removal hints, while a lock held by a running gos is reported as fine. Neither check touches anything.
- `install.sh` now prints concrete next steps after installing (fix PATH if the bin dir is off it, `gos latest`, `gos completions <shell> --install` for the detected shell, `gos help`) instead of only "Run 'gos help'".
- Detect the BSD and non-x86 targets go.dev publishes archives for: FreeBSD, OpenBSD, NetBSD, and DragonFly, plus `riscv64`, `loong64`, `ppc64le`, `ppc64`, and `s390x`.
- Add `gos completions <shell> --install` to write the completion to the shell's standard per-user directory (XDG-aware) instead of only printing it; it never edits rc files.
- Add `gos each <v1,v2,...> [--] <command>` to run a command against several side-by-side Go versions in one shot (installing any that are missing) and print a color-coded pass/fail summary, exiting non-zero if any version fails.
- Ship a `gos.1` man page generated from the command manifest (installed by the Homebrew formula), so `man gos` documents every command, and it can never drift from `gos help`.
- `gos doctor` now notes when `GOTOOLCHAIN` is active, explaining that per-module toolchain switching composes with the go gos manages on `PATH`.

### Performance

- Request gzip for the go.dev downloads feed (`--compressed`), cutting the ~2.1 MB feed to ~0.5 MB on every `list`/`check`/`install` that resolves a checksum.
- Extract cached archives in place on a cache hit instead of copying the ~70 MB file into a temp dir and re-hashing it.
- Resume interrupted archive downloads: a checksum-backed download now streams to a persistent `.partial` in the cache dir with `curl -C -`, so retrying after a dropped 70 MB transfer continues instead of restarting; the verified partial is promoted straight to the cache, a checksum mismatch discards it, and `gos prune` reclaims stray partials.
- Resolve install checksums from the small default downloads feed first and only escalate to the multi-megabyte `include=all` feed when the requested version is older than the last two minors, so installing a recent version no longer downloads the full release history.

### Fixed

- `gos prune` now also reclaims the discovery feed cache (`feed-default.json` and `feed-all.json`), which it left behind despite living in `GOS_CACHE_DIR`; the all-versions feed alone can hold megabytes of regenerable metadata. `--dry-run` previews it and `--json` gains `removed_feed_files` and `removed_feed_bytes`.
- Honor the discovery feed cache on GNU coreutils. The cache-age check read the timestamp with BSD `stat -f` first; on Linux (and Windows Git Bash) `-f` means `--file-system` and returned a non-timestamp value instead of failing, so the cache was never fresh and every command re-fetched the feed. It now tries GNU `stat -c` first and falls back to BSD `stat -f`.

### Changed

- Refresh the README feature list and terminal demo for the 1.8.0 command surface (`list --minor`, `pin` defaults, `use --print`, `run --`, dry-run previews, `uninstall --inactive`, `help <command>`, and the full status dashboard).

### Security

- Pin every GitHub Actions dependency to a full commit SHA (Dependabot still tracks upgrades through the version comment), removing the mutable-tag supply-chain risk and satisfying the OpenSSF Scorecard `Pinned-Dependencies` check.
- Add an OpenSSF Scorecard workflow that runs weekly and on pushes to `main`, publishing results to the public Scorecard API and to code scanning; surface CI and Scorecard badges in the README.

## [1.8.0] - 2026-07-16

### Added

- Add `scripts/validate-local.bash --required-only` so contributors can run required validation gates while explicitly skipping optional local tools.
- Show curl/wget download progress for archive downloads only when stderr is an interactive TTY, while keeping pipes, JSON, and CI output quiet.
- Style interactive `gos doctor` checks and stderr `Error:`/`Warning:` lines with color and symbols while honoring `NO_COLOR`, `GOS_NO_COLOR=1`, pipes, and JSON output.
- Add a best-effort `gos` self-version check to `gos check`, including JSON metadata and a `gos self-update` hint when a newer release is available.
- Add a pinned `shfmt` CI check and apply the initial repository shell formatting pass.
- Harden feature tests for semantic Go version sorting and `gos self-update` replacement failures.
- Add a shared shell test helper library and continue migrating shell suites to it.
- Add a README terminal demo rendered from real command output, with a committed `docs/demo.tape` VHS source for regenerating it.
- Add `gos list --minor` to keep only the newest version per minor (combines with `--installed` and `--json`), turning the 300-line full listing into a one-screen overview.

### Changed

- Clarify the release checklist around curated `Unreleased` notes, fallback changelog generation, and the current validation bundle.
- Include and harden Chocolatey PowerShell scripts in local and CI syntax validation, with workflow invariants that keep tracked shell/PowerShell files covered by `scripts/validate-local.bash`.
- Harden Windows package metadata helpers so they reject ambiguous usage, avoid partial Chocolatey/Winget rewrites, and refuse placeholder SHA256 checksums.
- Harden release-note and Homebrew tap helpers with strict input validation, data-safe template rendering, and exact metadata-stanza checks before publication.
- Remove temporary Homebrew tap checkouts after successful, failed, and idempotent publication attempts.
- Preserve changelog permissions during atomic release rewrites, reject invalid release dates and previous tags, and require exactly one Chocolatey, Winget, and workflow version field before publication.
- Make command-surface regeneration transactional so late generator failures restore README, `gos.sh`, and standalone completions without changing their contents or file modes.
- Reject invalid `install.sh` arguments and ambiguous `GOS_BIN_DIR` paths before network access, and keep optional gos release checks HTTPS-only, time-bounded, restricted to canonical tags from this repository, and reported only when semantically newer.
- Unknown-command suggestions now also catch transpositions and doubled, dropped, or replaced letters (`gos isntall` suggests `install`), instead of only prefix matches.
- `gos status` and `gos prune` now report cache sizes in human-readable binary units (`123.4 MiB`) instead of raw byte counts, `gos prune` reports how much space it freed, and `gos prune --json` gains a `removed_bytes` field. JSON byte fields stay raw.
- Interactive `gos status` and `gos check` now color semantic values (active and matching versions green, pending updates yellow) with the same TTY, `NO_COLOR`, and JSON gating as `gos doctor`.
- `gos pin` without a version now pins the currently active Go instead of failing, so "make this project use what I am running" is one command.
- Interactive `gos list --installed` now highlights the active version in green with an `(active)` marker; piped output keeps the bare one-per-line contract.
- `gos install` with a version the go.dev downloads feed does not list now fails immediately with a clear error and a `gos list` hint, instead of attempting a download that ends in "may not exist". When the feed or its parsers are unavailable the previous attempt-and-report behavior is kept.
- `gos status` now reports which version the rollback slot contains (`Rollback: available (go1.25.2)`), and `gos status --json` gains a `rollback_version` field.
- Add `gos use --print [path]` to resolve the project's Go version without installing it, with `--json` for scripts; the read-only resolution neither takes nor is blocked by the mutation lock.
- Dynamic completion suggestions for `gos install`/`gos run` now collapse cached remote versions to the newest release per minor, so tab completion offers a screenful instead of the full 300-entry history; installed versions always stay individually completable.
- Add `gos prune --dry-run` to preview what would be reclaimed (archives with sizes, rollback copy, orphaned backups) without deleting anything; the preview neither takes nor is blocked by the mutation lock, and `--json` gains a `dry_run` field.
- Add `gos help <command>` for single-command usage straight from the command manifest, with typo suggestions for unknown names; all three shell completions complete the command argument.
- Add `gos uninstall --inactive [--dry-run]` to remove every side-by-side version except the active one in a single command, reporting the space it reclaims; the rollback target is kept with a hint, and the dry run previews without deleting or taking the mutation lock.
- `gos uninstall <version> --dry-run` now previews a single-version removal too, matching the `--inactive` and `gos prune` dry runs.
- `gos status` now surfaces crash residue (orphaned backups with a `gos prune --rollback` hint) and the mutation lock (held by which PID, or stale with a removal hint); the JSON output gains `orphaned_backups` and `lock` fields.
- `gos run -- <command>` (no version) now runs the command with the version the surrounding project requests, resolved like `gos use`; the resolution notice goes to stderr so the command's stdout stays clean for pipes.

### Fixed

- The release workflow now builds `gos-windows.zip` once in the version-bump job and publishes that exact artifact, instead of rebuilding it in the release job and requiring bit-identical zip output across runners; a mismatched rebuild aborted the v1.8.0 release before any asset was published.
- Compare gos release versions without shell integer limits, preserving correct ordering for every valid SemVer numeric identifier.
- Keep `gos check` and `gos latest` from offering or performing a downgrade when the active Go is newer than the latest stable feed release.
- Sort Go releases without numeric size limits and ignore malformed version metadata in lists and completion candidates.
- Resolve the latest stable Go and bare `X.Y` requests by semantic version rather than relying on downloads-feed order.
- Handle arbitrarily large `GOS_FEED_TTL` values without shell integer errors, and treat zero-padded zero values as disabling the discovery cache.
- Reject non-numeric `GOS_FEED_TTL` values before remote discovery and report them through `gos doctor`.

### Security

- Reject root-level `GOS_VERSIONS_DIR` values and version roots that overlap the active `GOS_INSTALL_DIR` before lock, network, or activation work.
- Reject unknown `GOS_REQUIRE_CHECKSUM` values before downloads in both install paths, and report the invalid policy through `gos doctor`.
- Require exact self-update version and checksum metadata, and prepare the standalone installer executable before replacing the current binary.
- Keep standalone installer and Homebrew host-key metadata downloads on HTTPS redirects, and bound the best-effort GitHub metadata lookup.
- Keep curl redirects HTTPS-only for Go feeds, archives, checksum manifests, and self-update assets, and refuse self-update releases with malformed or older versions before replacement.
- Pass Homebrew tap deploy-key paths to SSH as opaque arguments so shell syntax in caller-provided filenames cannot execute.

## [1.7.0] - 2026-07-14

### Added

- Add `gos completions <bash|zsh|fish>` so single-file installs can print shell completions without needing the repository checkout.
- Add `.tool-versions` support to `gos use` for asdf/mise-style `golang` or `go` version files.
- Add "Did you mean?" suggestions for unknown command prefixes.
- Add offline introspection commands: `gos status` for a local dashboard and `gos which [version]` for active or side-by-side Go paths.
- Add a discovery-only Go feed cache for `list`, `platforms`, `check`, and shell completion version suggestions, controlled by `GOS_FEED_TTL`.
- Add dynamic installed/cached version suggestions to Bash, Zsh, and Fish completions without making completion paths touch the network.
- Add a portable `.gos-lock` around mutating commands so concurrent installs, switches, rollbacks, uninstalls, and rollback pruning fail fast instead of racing.
- Add `gos doctor --fix` for safe, idempotent setup fixes: create missing install parents/cache directories and print the shell setup line without editing shell files.
- Add `gos run <version> [--] <command>` to run commands with side-by-side Go versions without changing the active global install.
- Add `gos env --auto` and `gos env --auto --fish` to emit opt-in per-shell hooks that switch `PATH` to installed project versions without mutating global state.

### Changed

- Clarify README completion setup: Homebrew installs completion files automatically; other install methods should use `gos completions <shell>`.
- Fix the README `gos list` example to show the real ascending version order.
- Harden feature tests with parseable-JSON checks, plain `gos list` ordering coverage, strict feed-checksum mode coverage, hostile `gos env` quoting cases, and mirror trailing-slash normalization.

## [1.6.0] - 2026-07-06

### Added

- Add opt-in side-by-side version management: with `GOS_VERSIONS_DIR` set, every Go version stays installed under its own directory, `GOS_INSTALL_DIR` becomes a symlink to the active one, switching is an instant re-link, and `gos uninstall <version>` plus `gos list --installed` manage the set.
- Add `gos env [--fish] [--json]` to print the PATH setup line for the managed Go (`eval "$(gos env)"`).
- Add `GOS_REQUIRE_CHECKSUM=feed` to require the archive digest to come from the go.dev downloads feed (cross-origin), rejecting the same-origin `.sha256` fallback.
- Add a nightly canary workflow that exercises `check`, `install`, `latest`, `rollback`, and side-by-side mode against the live go.dev feed on Linux, macOS, and Windows.
- Add functional tests for the Homebrew tap publish script against a local tap repository (which caught and fixed a first-publish bug: the tap's `Formula/` directory is now created when missing).
- Add `gos check` to report whether a newer stable Go is available, with `--json` support for scripts and CI.
- Add `gos self-update` to upgrade gos itself from the latest release, verified against the published `checksums.txt` manifest and syntax-checked before activation.
- Add `GOS_DOWNLOAD_MIRROR` to download Go archives from an HTTPS mirror while still verifying official go.dev checksum metadata; unverifiable mirror downloads fail closed.
- Add `gos prune --json` machine-readable output.
- Add `gos install 1.22`-style bare minor versions: they now resolve to the newest matching patch release instead of failing with a 404 (also fixes `gos use` with a `go 1.22` directive in `go.mod`).
- Add `gos prune [--rollback]` to remove cached Go archives and, optionally, the rollback installation.
- Add a `.sha256` companion-file checksum fallback so downloads are verified even without `jq`/`python3`.
- Map `armv7l`/`armv8l` hardware to Go's `armv6l` builds so 32-bit Raspberry Pi OS installs work.

### Changed

- Homebrew install now uses the central `johnny4young/homebrew-tap` tap (`brew install johnny4young/tap/gos`). The deprecated `johnny4young/gos` tap re-points existing users automatically via `tap_migrations.json`, so no manual re-tap is needed. Releases now publish `Formula/gos.rb` to the central tap with the vendored `scripts/update-homebrew-tap.sh`.
- `gos latest` now resolves the version and its checksum from a single downloads-feed request.
- Version listing and latest-version parsing prefer `python3` before falling back to text scraping when `jq` is missing.
- `GOS_INSTALL_DIR` must now be an absolute path.
- Network failures in `latest`, `install`, `list`, and `platforms` now print actionable errors instead of aborting mid-command.
- Download commands use connection timeouts and retries instead of waiting indefinitely.

### Fixed

- Interrupted activations now restore the previous installation from an exit trap — including a root-owned install, which the trap now restores with sudo — and the backup stays armed through validation so an interrupt during a validation-failure restore is still recovered. `gos prune` reports (and `--rollback` removes) orphaned crash-residue backups.
- `gos install`/`gos latest` no longer skip installing when a matching `go` elsewhere on `PATH` masks a missing or stale managed install.
- `_gos_sudo` keeps command stdout and stderr separate, so tool warnings no longer leak into data output.
- The Homebrew tap publish pins GitHub's SSH host keys (fetched over TLS from the GitHub meta API) instead of trust-on-first-use.
- The Windows installer and uninstaller edit the user `PATH` through the registry API, preserving `REG_EXPAND_SZ` values and broadcasting the environment change.
- The changelog release helper now fails on a heading-only `Unreleased` section instead of silently discarding curated headings.
- `gos list` now orders pre-releases semantically: `1.24rc2` sorts before `1.24.0` instead of interleaving with patch releases.
- A broken `go` binary on `PATH` (wrong architecture, corrupt install) no longer aborts `gos current`, `gos install`, or `gos latest`; gos now treats it as "no Go installed" and can repair it.
- Trailing slashes in `GOS_INSTALL_DIR` are normalized, so backups and rollbacks are siblings of the install directory instead of failing inside it.
- `GOS_INSTALL_DIR` values containing `.`/`..` components or control characters are rejected, closing a textual bypass of the system-critical path denylist.
- `gos latest` on a machine without Go prints `Current: none` instead of `Current: gonone`.
- `gos doctor` no longer reports a false checksum-tool warning when gos runs from stdin (`curl | bash -s doctor`), resolves symlinked installs when checking completions, and recognizes `go.exe` under the install dir on Windows.
- `gos platforms` without `jq`/`python3` no longer emits source/installer artifacts (e.g. `go1.x.src.tar.gz`) as bogus platforms, and the last-resort feed parser no longer drops rc/beta versions.
- All single-purpose commands (`install`, `uninstall`, `latest`, `platforms`, `use`, `pin`, `rollback`, `self-update`) reject unexpected trailing arguments instead of silently ignoring them, and `gos check`/`current`/`version`/`doctor` reject unknown flags.
- `gos uninstall` resolves a bare `X.Y` to the matching installed patch release (like `gos install`), and its active-version guard compares by device and inode so a differently spelled but equivalent versions directory cannot bypass it.
- Rollback save and `gos prune` handle a dangling rollback symlink left after uninstalling its target, replacing it instead of stranding the newly saved backup.
- `gos doctor`'s checksum-hash check now hashes a throwaway file, catching a present-but-broken SHA256 tool, and `_gos_self_path` resolves symlinks without `realpath` on older macOS.
- `.go-version`/`go.mod` lookup now also finds manifests at the filesystem root.
- The release workflow now verifies installer patching, pushes the release commit and tag atomically, marks `-rc` versions as pre-releases (keeping them out of `releases/latest` and the Homebrew tap), requires tag-push releases to point at commits on `main`, asserts the stamped `GOS_VERSION` matches the tag, and serializes concurrent runs.
- The Windows release package pins `gos.sh`'s executable bit so the zip checksum cannot drift with checkout file modes.
- The Homebrew tap publish step retries with a rebase when a concurrent sibling release pushes first.
- The changelog release helper no longer trips bash 3.2's empty-array handling when no previous tag exists.
- Interrupted installs no longer leak temporary staging directories; cleanup now runs from an exit trap in `gos.sh` and `install.sh`.
- The Windows installer no longer downgrades TLS 1.3-capable connections to TLS 1.2; it now enforces a TLS 1.2 floor instead.
- `install.sh` executes only after the full script is downloaded and parsed, supports `wget` when `curl` is missing, honors `GOS_REQUIRE_CHECKSUM=1`, and fails with a clear message when sudo is unavailable.
- `gos list --json` no longer emits a truncated JSON document when the feed request fails.
- Sudo retry detection now works on non-English locales.
- `gos doctor` completions check now resolves the script directory correctly when invoked as `bash gos.sh`.
- Feature tests no longer hard-code the released version, and Ruby-based checks run under any locale.

### Security

- `gos env` now single-quotes the emitted `PATH` entry, so a `GOS_INSTALL_DIR` containing shell metacharacters can no longer inject commands when the documented `eval "$(gos env)"` (or `gos env --fish | source`) runs.
- `gos self-update` now fails closed: it refuses to replace the running script when the release `checksums.txt` manifest is missing or unreadable, instead of proceeding with an unverifiable download.

## [1.5.0] - 2026-05-12

### Changed

- Add open source community standards.
- Bump actions/checkout from 5 to 6.
- Accept actions/checkout@v6 in workflow invariants.
- Clarify changelog requirement.

### Fixed

- Preserve rollback backups when install parent needs sudo.
- Retry with sudo on permission errors.
- Generate changelog notes during manual release.

## [1.4.3] - 2026-05-08

### Changed

- Add project-aware version switching with `gos use` and `.go-version` pinning with `gos pin`.
- Add `gos doctor` diagnostics for PATH, permissions, checksum tools, archive tools, and shell completions.
- Add verified archive caching, `gos rollback`, platform discovery, and JSON output for script-friendly commands.
- Add CI coverage for pull requests and pushes across ShellCheck, workflow validation, and Linux/macOS/Windows smoke tests.
- Restore Winget and Chocolatey packaging metadata as a DevEx distribution track, with guardrails against stale versions and placeholder checksums.
- Add PowerShell as the primary Windows installer strategy, with release packaging for a checksum-verified `gos-windows.zip` asset.
- Document that rerunning the PowerShell installer updates `gos` without installing Go by default.
- Add Windows CI coverage that functionally installs, updates, and uninstalls `gos` through `install.ps1`.
- Automate Chocolatey and Winget metadata updates from the same Windows release asset checksum.
- Add a maintainer release checklist covering GitHub assets, Homebrew, PowerShell, package metadata, README commands, changelog anchors, and smoke checks.

### Fixed

- Fix release changelog automation so releases use curated `Unreleased` notes, keep `Unreleased` at the top, and fail instead of creating empty release sections.
- Create missing installer target directories for custom `GOS_BIN_DIR` and `GOS_INSTALL_DIR` paths when possible.

### Security

- Add `SECURITY.md` with vulnerability reporting instructions, supported versions, and the installer trust model.
- Harden Windows zip extraction by preferring `unzip`/`tar` and passing PowerShell fallback paths through environment variables with `-LiteralPath`.
- Harden release workflow permissions, semver tag validation, and artifact provenance attestations for release assets.
- Replace Go installations transactionally so failed extraction or activation keeps the previous install intact.
- Verify checksums for historical Go versions using the full downloads feed, with `GOS_REQUIRE_CHECKSUM=1` for fail-closed installs.

## [1.4.2] - 2026-04-26

### Changed

- Maintenance release with no user-facing changes.

## [1.4.1] - 2026-04-26

### Changed

- Merge pull request #1 from johnny4young/claude/security-code-cleanup-SWsa3

## [1.4.0] - 2026-03-24

### Changed

- update update-formula job to push to homebrew-gos tap repo

## [1.3.0] - 2026-03-24

### Fixed

- add python3 fallback for checksum verification without jq

## [1.1.0] - 2025-03-10

### Added

- Enable release automation via GitHub Actions `workflow_dispatch`
- Add Homebrew tap support and auto-update formula on release
- Verify SHA256 checksum after download

### Fixed

- Clean up temp directory on extraction failure
- Use `$TMPDIR` for temp files, replace emoji with plain text
- Use jq for JSON parsing when available, relax grep pattern
- Replace `sort -V` with numeric sort for portability
- Add wget fallback for systems without curl
- Use sudo only when needed, never on Windows
- Add zip extraction fallbacks for Windows Git Bash

### Security

- Validate version input to prevent path traversal
- Add SHA256 integrity check to install.sh
- Warn user when checksum verification is skipped
- Validate `GOS_INSTALL_DIR` before `rm -rf`
- Use `mktemp` for unique temp directory to prevent TOCTOU attacks
- Only use sudo in install.sh when target dir is not writable
- Use `mktemp` in install.sh instead of hardcoded `/tmp`
- Remove `cmd.exe` call to prevent command injection on Windows
- Document HTTPS/CA trust model in download functions

## [1.0.0] - 2025-01-15

### Added

- `gos latest` — install the latest stable Go version
- `gos install <version>` — install a specific Go version
- `gos current` — show the currently active Go version
- `gos list` — list all available Go versions
- `gos version` — show gos version
- `gos help` — show help message
- Cross-platform support: macOS, Linux, Windows (Git Bash / WSL)
- Auto-detection of OS and CPU architecture
- `GOS_INSTALL_DIR` environment variable for custom install paths
- One-liner installer via `curl | bash`
- Homebrew formula


[Unreleased]: https://github.com/johnny4young/gos/compare/v1.14.0...HEAD
[1.14.0]: https://github.com/johnny4young/gos/compare/v1.13.0...v1.14.0
[1.13.0]: https://github.com/johnny4young/gos/compare/v1.12.0...v1.13.0
[1.12.0]: https://github.com/johnny4young/gos/compare/v1.11.1...v1.12.0
[1.11.1]: https://github.com/johnny4young/gos/compare/v1.11.0...v1.11.1
[1.11.0]: https://github.com/johnny4young/gos/compare/v1.10.0...v1.11.0
[1.10.0]: https://github.com/johnny4young/gos/compare/v1.9.0...v1.10.0
[1.9.0]: https://github.com/johnny4young/gos/compare/v1.8.0...v1.9.0
[1.8.0]: https://github.com/johnny4young/gos/compare/v1.7.0...v1.8.0
[1.7.0]: https://github.com/johnny4young/gos/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/johnny4young/gos/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/johnny4young/gos/compare/v1.4.3...v1.5.0
[1.4.3]: https://github.com/johnny4young/gos/compare/v1.4.2...v1.4.3
[1.4.2]: https://github.com/johnny4young/gos/releases/tag/v1.4.2
[1.4.1]: https://github.com/johnny4young/gos/releases/tag/v1.4.1
[1.4.0]: https://github.com/johnny4young/gos/releases/tag/v1.4.0
[1.3.0]: https://github.com/johnny4young/gos/releases/tag/v1.3.0
[1.1.0]: https://github.com/johnny4young/gos/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/johnny4young/gos/releases/tag/v1.0.0

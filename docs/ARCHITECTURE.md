# Architecture

gos is one Bash script. This page is the map a contributor needs to change it
safely: where things live in `gos.sh`, how a command becomes help, docs, and
completions, how an install stays crash-safe, what gos keeps on disk, and the
constraints (bash 3.2, no dependencies) that decide what code is acceptable.

## Why one file

`gos.sh` is the product, not a build artifact. Users are asked to `curl | bash`
it, so the whole thing has to be readable before it runs, and it has to run on a
stock machine: bash 3.2 (macOS ships that), plus `curl` or `wget`, `tar`, and a
SHA-256 tool. `jq` or `python3` make feed parsing nicer but a `grep` scrape works
without them. gos never installs optional parser dependencies or generates
runtime code; it only downloads the release metadata and Go archives requested
by its commands.

That is why there is no module system, no config file, no generated per-version
shim layer, no telemetry, and no rewrite in Go: a Go version manager that needs
Go is a bootstrap paradox, and every one of those would cost the auditability
that makes `curl | bash` defensible. The packaged Windows `gos.cmd` launcher is
the narrow exception that locates Git Bash and delegates to the same `gos.sh`.

## Map of `gos.sh`

Sections, in file order, with the functions that matter:

| Section | What lives there |
|---|---|
| Configuration | `GOS_*` defaults from the environment (including Unix `GOS_HOME` single-knob derivation); trailing-slash normalization. Every user-facing knob is an env var (see README "Configuration"). |
| Helpers | `_gos_cleanup_tmp` (the EXIT trap), lazy `_gos_os`/`_gos_arch`/`_gos_macos_version` (arch honors `GOS_ARCH` and detects macOS Rosetta 2), minimum macOS guard (`_gos_min_macos_for_go`, `_gos_platform_supports`, `GOS_ALLOW_UNSUPPORTED_OS`), JSON escaping, color gating (`_gos_color_enabled` is TTY-only and off under `--json`/`NO_COLOR`), `_gos_error`/`_gos_warning`/`_gos_progress`, version normalization (`_gos_normalize_version`), path validation (`_gos_reject_unsafe_path`, `_gos_validate_install_dir`, `_gos_validate_versions_dir`, `_gos_validate_cache_dir`), download helpers (`_gos_download`, `_gos_download_stdout`, BusyBox `wget` detection). |
| Go downloads feed | `_gos_feed_json` (memoized per run, optional on-disk TTL cache), the jq → python3 → grep parser cascade (`_gos_feed_versions`, `_gos_fetch_checksum`, `_gos_platforms_for_version`), `_gos_resolve_latest` (macOS-compatible latest selection), `_gos_resolve_bare_minor`. |
| Checksums and cache | `_gos_sha256` (`sha256sum`, `shasum`, BSD `sha256 -q`, NetBSD `cksum -a sha256 -q`), `_gos_try_cache`, `_gos_store_cache`, per-archive `.partial.lock` concurrency guard, fail-closed checksum policy (`GOS_REQUIRE_CHECKSUM` / `GOS_ALLOW_UNVERIFIED`), the `.sha256` companion fallback. |
| Privilege and locking | `_gos_needs_sudo` / `_gos_sudo` / `_gos_sudo_for` (escalation decided per target path), `_gos_check_tree_ownership`, `_gos_acquire_lock` / `_gos_release_lock` / `_gos_lock_state`. |
| Activation | `_gos_activate_install` (move or link), `_gos_activate_rollback`, `_gos_restore_backup`, `_gos_rollback_state`, `_gos_obtain_archive` (package name, checksum, cache/download/local file, verification; shared with `gos verify`), `_gos_install_version` (the whole install pipeline), `_gos_warn_path_go` (warns when the user's shell will not run the activated Go; `_gos_predict_path_go` is the one place that predicts what the auto-switch hook or direnv does next, so change it together with the hooks and `use_gos`, which exports `GOS_DIRENV_DIR` and `GOS_DIRENV_BIN` for it and for `gos doctor`). |
| Project resolution | `.go-version` / `.tool-versions` / `go.work` (`GOWORK`) / `go.mod` readers, `_gos_find_go_work`, `_gos_find_go_mod`, `_gos_resolve_project_version` (returns 1 when nothing is declared, 2 when a manifest has no version, 3 when gos does not accept the version, cut with a `...` mark when it is long), `_gos_resolve_installed_version`, `_gos_newest_installed_patch` (offline choice for a bare `X.Y`), `_gos_select_minor` (the choice `run` and `each` make, which may read the feed). An explicit `GOWORK` file with a version loses only to pins at or below the nearest `go.mod` or, without one, in the start directory; the auto-switch hooks keep their cache key wide enough to notice a `go.mod` appearing above an ancestor pin. |
| Version ordering | `_gos_sort_versions` (awk, semantic: beta < rc < release), `_gos_go_version_is_newer`, `_gos_newest_per_minor`, `_gos_semver_is_newer` for gos's own version. |
| Commands | one `cmd_<name>` per command in the manifest, plus hidden `cmd___commands`, `cmd___versions`, `cmd___project_version` used by completions, the auto-switch hook and `use_gos`. |
| Completions | the three shell completions embedded as heredocs between `# gos-completions:<shell>:begin/end` markers (generated, never edited by hand). |
| Manifest and help | `_gos_command_manifest` (the source of truth), `cmd_help`, `_gos_suggest_command`. |
| Entrypoint | `main`: leading `--json` gate, per-command preconditions (validations, lock), dispatch. |

## The command manifest

`_gos_command_manifest` reads a heredoc of `name|usage|description|group` lines and
formats effective usage by appending JSON options from `GOS_JSON_COMMANDS`
(including `use`, which supports `--json` with or without `--print`).
Entries are ordered by task group for help and generated command lists.
`__commands --details` retains the three-field `name|usage|description` format;
`__commands --details --json` includes the additive `group` field.
This effective manifest, together with `_gos_env_manifest` (`gos __env`,
`name|readers|default|description`), is the single source for:

- `gos help` and `gos help <command>`, and any usage lines emitted through
  `_gos_usage` (some argument errors emit only a diagnostic)
- the README command table and configuration table
- the man page `docs/gos.1` (COMMANDS and ENVIRONMENT)
- the command lists inside the three completion files
- the completions embedded back into `gos.sh`

`scripts/sync-command-surfaces.bash` is the only generator: one Ruby target
table names every marked block (or whole file) and its renderer, everything is
rendered in memory first, `--check` reports every stale surface at once, and
`--write` first requires successful, nonempty target discovery (`--targets`),
snapshots those files, and restores them if a write fails. It is a CI gate, so
none of those surfaces can drift from the manifests.
The per-command *flag* completions below the generated markers are still hand
written in each shell file. Tests compare them with effective manifest flags
(including JSON) and exercise Bash/Fish queries and real Zsh ZLE completion in
an isolated, time-bounded pseudo-terminal.

Adding a command therefore means: one manifest line, one `cmd_<name>` function,
one dispatcher case (with the right preconditions), the flag arms in the three
completion files, tests, and a CHANGELOG entry; then `--write`.

Because `|` is the field separator, a usage or description can never contain
one.

## The install transaction

`_gos_install_version` is a pipeline whose only irreversible step is the last
one:

1. Validate the version, host macOS minimum version (on `darwin` when `sw_vers` reports a version and `GOS_ALLOW_UNSUPPORTED_OS` is not `1`), and target directories; fail before any network
   access on bad configuration.
2. Resolve the expected checksum: default feed first (small, fresh), then the
   `include=all` feed for older versions, then the `.sha256` companion file next
   to the archive. Verification is **fail-closed by default** (exit `4`) when
   checksum metadata or a local SHA-256 tool is missing unless
   `GOS_ALLOW_UNVERIFIED=1` is explicitly set; `GOS_REQUIRE_CHECKSUM=1`
   disallows `GOS_ALLOW_UNVERIFIED=1`, and `=feed` additionally refuses the
   same-origin companion file.
3. Snapshot a cached archive into private staging and reuse it if its hash
   matches; otherwise acquire a per-archive `.partial.lock` in `GOS_CACHE_DIR`
   (falling back to private staging when another process holds the lock) to
   download to a resumable `.partial` (curl `-C -`), snapshot the completed
   transfer, and verify the snapshot. Hashing and extraction always use the same
   private file. Publish verified bytes through a temporary sibling and atomic
   rename; a cache write failure only warns and never prevents installing the
   verified snapshot.
4. Pre-inspect archive entries (`tar -tzf`/`-tvzf`, `unzip -Z1`/`-Z`, or
   PowerShell `ZipFile`) to reject path traversal, absolute paths, entries
   outside `go/`, device/FIFO/hardlink entries, and symlinks; archives listed
   with `tar` are also rejected for any setuid or setgid entry. Extract into a
   temp staging directory (`mktemp -d`, removed by the EXIT trap), verify no
   escaping symlinks were created, and check that `go/bin/go` exists. When
   `GOS_VERIFY=sumdb` is set (Go 1.21+), fetch the `h1:` digest over HTTPS from
   `GOS_SUMDB_URL` and verify the `GOS_GOPROXY_URL` toolchain module zip
   (capped at Go's 500 MiB module limit) and staged `go` tree byte-for-byte
   before the `--from-file` `go version` probe (rejecting unexpected symlinks
   and unexpected files under `bin/`, `pkg/`, `src/`, `lib/`, and deferring
   archive caching until sumdb passes). `_gos_sumdb_authenticate` checks the
   sumdb signature and inclusion proof before the module zip download, with
   Python embedded in `_gos_sumdb_note_helper`. Only a `python3` that is missing
   or fails its probe (`_gos_sumdb_python`, run from `/` so that the current
   directory cannot choose the interpreter) leaves the signature unchecked (exit `4` with
   `GOS_REQUIRE_SUMDB_SIGNATURE=1`); every later failure is a rejection, so a
   server cannot downgrade the check. Any mismatch or fetch error aborts with
   exit `4` without caching or touching `GOS_INSTALL_DIR`. Preflight rejects
   credentials in either URL (they would show in `ps`); only endpoints changed
   from the public defaults turn `~/.netrc` on (`--netrc-optional` for
   `curl`), and every other request passes `-e netrc=off` to `wget`.
5. Activate. Flat layout: rename the staged tree into `GOS_INSTALL_DIR`.
   Side-by-side layout (`GOS_VERSIONS_DIR` or Unix `GOS_HOME` set): move it to
   `GOS_VERSIONS_DIR/go<version>` and point the `GOS_INSTALL_DIR` symlink at it.

Activation (`_gos_activate_install`) is the same saga in both layouts:

```
mv  GOS_INSTALL_DIR  ->  GOS_INSTALL_DIR.gos-backup.<pid>     (backup)
mv/ln  new tree     ->  GOS_INSTALL_DIR                       (activate)
GOS_INSTALL_DIR/bin/go version                                (validate)
mv  backup          ->  GOS_INSTALL_DIR.gos-rollback           (keep for gos rollback)
```

Between the first and the second step the machine has no Go. That window is
covered by `GOS_ACTIVATION_BACKUP`: while it is set, the EXIT trap
(`_gos_cleanup_tmp`, also reached from the INT/TERM traps) moves the backup back
if the slot is empty. It is armed before the backup rename (Bash can defer a
trapped signal until the foreground `mv` returns), kept armed
through validation and any restore attempt, and cleared only once the swap is
complete or the restore succeeded. `gos rollback` (`_gos_activate_rollback`)
runs the same saga with the rollback slot as the source. Both activation paths
require a successful probe and recognizable `go version` stdout, using the same
validator as `doctor` (including vendor/development versions and a final Windows
CR). Empty or malformed output restores the displaced installation even when
the probe exits successfully. Runtime stderr stays visible in its own channel;
a diagnostic alone cannot identify the toolchain, and a warning does not reject
otherwise valid stdout.

When the staged tree is on another filesystem than the slot, the activating `mv`
is a copy. `_gos_fill_slot` records it, so if it is interrupted the EXIT trap
first removes the partial slot. A slot whose `mv` finished, or that already holds
the restored Go, is left alone.

Commands that mutate a Go installation hold `GOS_INSTALL_DIR.gos-lock/` (a
`mkdir` lock with `pid` and `host` files inside) so concurrent installs,
switches, and rollbacks fail fast instead of racing (or wait up to
`GOS_LOCK_WAIT` seconds per lock while another process holds it locally; stale and
foreign-host locks always fail fast). On release, `_gos_release_lock` verifies
the lock still belongs to this process (`pid` and `host`) before removing it.
`mkdir` excludes everyone once the directory exists, but creating `pid` with
`O_EXCL` (`noclobber`) decides who owns the lock, because uutils `mkdir` can
report success to two racing callers; `.partial.lock` and its `.reclaim`
guard work the same way. Release
deletes `pid` last and then calls `rmdir`, so it cannot remove a claim made in
between. If neither the user nor `sudo` can write `pid`, a mutation lock still
relies on `mkdir` alone. A `.partial.lock` or `.reclaim` guard is
left from a crash if its process is dead or if it has had no `pid` for 60 seconds
(and, for a lock, its `.partial` has not changed in that time). The next install
that needs it clears it. Only `prune` and `self-uninstall` also clear a guard that
old whose `pid` is alive, because it may be a reused one, or that they cannot read,
if it is empty. A process reclaims a crashed lock from inside its guard
(`cd`), so if the guard was cleared meanwhile,
moving the lock's `pid` into it fails and the lock stays. `prune` and
`self-uninstall` delete a `.partial` only while they hold its lock, or the guard of
a crashed one, unless the disk is so full that nobody can create either.
Partial locks record no `host`, so a crashed download can still be reclaimed after
the host is renamed; this is why `GOS_CACHE_DIR` must not be shared across hosts
or containers.
Locks and parent directories created through `sudo` get explicit `0755`/`0644`
modes, so a strict root umask cannot hide them from the user; release reads its
own lock with `sudo cat` if it still cannot be read. Parent directories that gos
creates as root get `0755` too, except that below a directory other accounts can
write to they still follow its default ACL.
In side-by-side mode, mutating commands also acquire `GOS_VERSIONS_DIR/.gos-lock/` in fixed order
(`GOS_INSTALL_DIR.gos-lock` -> `GOS_VERSIONS_DIR/.gos-lock`, releasing in
reverse order and rolling back the first lock on contention) so multiple
activation roots sharing one `GOS_VERSIONS_DIR` cannot race on shared version
trees. The versions lock lives inside the tree, so every path that reaches it
on one host (a symlink or bind mount) takes the same lock, and a user-owned
versions dir under a root-owned parent needs no sudo for it. When the tree is
not writable by the user, commands that only switch to an installed version
skip the versions lock; installs, uninstalls and `prune --rollback` removals
inside the tree still take it, escalating if needed, before any check or removal.
An install rechecks for the version once it holds the lock, only installs
create a missing tree, and `prune --rollback` keeps any tree residue it did not
list while holding the lock. In a tree the user cannot write, failing to
take that lock fails `prune --rollback` only if the tree holds backups: leftover
staging directories are harmless, so gos warns and keeps them. Known trade-off of the read-only skip: a switch
there does not block a privileged uninstall or replacement from another root,
though activation re-checks the symlink target after the swap and fails with
exit 1 if the target disappeared mid-switch. Stale detection checks the
lock's pid on the local host only, so sharing one tree across containers or
hosts is not supported; locks whose recorded `host` differs from the local host
are reported as `unknown` (never `stale`) so `status`/`doctor` do not suggest
removing a live foreign lock. A lock this user cannot read is `unreadable`: it
blocks and waits like a held one, and `_gos_lock_state` never calls `sudo` to
look inside. A parent directory this user cannot enter is reported the same way,
and taking a lock there fails with exit 1 before creating it. Version discovery
only matches
`go*` entries, so the lock is never listed as a version; `gos self-uninstall
--all` locks each path only if its parent already exists and drops the
versions lock right before `rmdir "$GOS_VERSIONS_DIR"`. `gos status --json`
reports it as `versions_lock`, separate from the install `lock`. Sharing `GOS_VERSIONS_DIR` across multiple
activation roots serializes concurrent mutations, but `gos uninstall` and
especially `gos uninstall --inactive` only inspect the invoking root's
`GOS_INSTALL_DIR` and rollback slot — running `gos uninstall --inactive` from
root A removes versions that root B still points at. `gos self-update` instead
locks only the resolved gos script path (`gos.sh.gos-lock/`): shells with
different `GOS_INSTALL_DIR` values can still replace the same script. Read-only
commands and dry runs never take a lock.

The PowerShell bootstrap installs gos itself, separately from the Go activation
transaction above. It stages incoming files and a `.gos-owned-files` receipt in
a unique sibling directory on the target filesystem. Each replaced file is
renamed into `backup/` before publishing its replacement; the receipt is
published last. A caught failure restores every available backup and removes
newly created files. An empty failed fresh-install directory is removed. If
restoration fails, the transaction directory is retained and named in the error
instead of deleting the remaining recovery copies. This is exception recovery,
not an atomic multi-file swap or a guarantee against process termination.

The receipt permits only `gos.sh`, `gos.cmd`, `uninstall.ps1`, and optional
`LICENSE`. Both bootstrap and uninstaller validate it before touching existing
files. Receipts also allow a partially removed installation to be uninstalled
again, and an empty directory left by a failed final delete is removed on
retry. PATH cleanup runs even when the directory is already gone.
Pre-receipt installs are recognized by the three gos scripts, and their
LICENSE is conservatively left unowned. Neither install nor uninstall recurses
through unrelated target contents; link and non-file collisions are refused.

## Privilege

gos never runs as root by itself. `_gos_sudo` escalates a single `mv`, `rm`,
`mkdir`, `ln`, `chown`, or `find` only when the nearest existing parent of the
path being written is not writable, retrying with `sudo` once when a plain
attempt fails with a permission error. The decision is made per target path
(`_gos_sudo_for`): the install slot may be root-owned while the versions tree
is the user's, and vice versa. No user-controlled string is ever interpolated
into a `sudo sh -c`. `gos` invokes plain `sudo` (never `sudo -n`) so piped
stdin in an interactive terminal, `SUDO_ASKPASS`, `sudo.conf` askpass helpers,
and passwordless PAM methods (such as Touch ID) keep working; when taking a
mutation lock or creating its parent directory fails because `sudo` failed or
is missing, `_gos_fail_unwritable` classifies it as `permission` (exit `6`).

When a Go tree's target needs `sudo`, or gos already runs as root
(`_gos_target_is_root_owned`, also used by `_gos_check_tree_ownership`),
`_gos_prepare_protected_tree` sets the validated tree's owner to `0:0` and its
modes to `a-s,u+rwX,go+rX,go-w`, and only then the backup and swap start. The
order depends on the uid, never on a path test another user could influence:

- With `sudo`, the tree first moves into a root-only (`0700`) sibling of the
  target, and gets its owner and modes there.
- As root, gos sets the tree's owner and modes only in its private extraction
  directory, which `_gos_make_work_dir` creates. It resolves `TMPDIR` once and
  uses only that physical path. If another account can change it (a `TMPDIR` in
  someone's home), gos warns and uses `/tmp`; a `/tmp` that fails the same check
  is used with a warning. It also points `TMPDIR` there, for here-documents and
  child tools; `run`, `each` and `bisect` give their command the caller's value
  back. Create every directory whose files are trusted by path with it, as
  `verify`, `self-verify` and `self-update` do, never with a plain `mktemp -d`.
  The tree then goes through the sibling only if the parent is root's and closed
  to other writers, or sticky; the sibling keeps the last rename atomic across
  filesystems.

On macOS both orders also remove the ACLs that `tar` restores from an archive.
Only files that have one are touched, because `chmod -N` fails on volumes that
cannot store ACLs, such as ExFAT.

`_gos_root_mkdir` creates root's directories from inside their parent. On Linux it
uses `mkdir -m` when only root can replace entries in that parent, because a
default ACL there overrides the umask. Elsewhere it uses only the umask: `-m` can
run `chmod` by path, which follows a link planted by anyone who can write there.

Root's file commands also skip the `sudo` retry, which keeps their stderr in a
`TMPDIR` file that its owner could swap for a link.

As root, the owner is `0:0` even in another user's directory. That user can plant
a link in the slot, and `mv` follows it: `0:0` does not stop that, but it keeps
the redirected tree out of their hands.

The result does not depend on the caller's umask, and the user can no longer
open it for writing. A file that a process of the same user already had open for
writing before the move stays writable through that descriptor, and the tree is
not validated again. `_gos_release_lock` removes the container.
Without root, trees in user-writable targets stay owned by the user.

Trees installed by older versions may still be writable by other accounts.
`_gos_check_tree_ownership` reads the owner and mode of the tree, `bin` and
`bin/go`; `gos doctor`, `gos rollback` and switches to an installed version
share it. It only looks at trees whose parent belongs to root: the owner of any
other parent can replace the whole tree, whoever owns it. It only warns and
prints the repair command. Rollback and switches warn after validation, so the
command names the tree that is now active; that validation has already run its
`bin/go`. `gos rollback --dry-run` checks the tree in the rollback slot. The
check does not walk the tree, follow a symlinked `bin` or `bin/go` (the repair
would not reach the target), or read the parent's mode, and the auto-switch hook
does not run it.

## Trust boundaries

- The version list and checksums come from `https://go.dev/dl/?mode=json`.
  Archives come from `https://go.dev/dl/` (redirecting to `dl.google.com`) or
  from `GOS_DOWNLOAD_MIRROR`; mirror bytes are only accepted when an official
  checksum verifies them.
- The on-disk feed cache (`feed-default.json`, `feed-all.json`, TTL
  `GOS_FEED_TTL`) is used for discovery only (`list`, `platforms`, `check`,
  completions, resolving a bare minor). A checksum lookup never reads it: if the
  in-memory copy came from disk, it is re-downloaded first.
- The `.sha256` companion file lives on the same host as the archive, so it is
  a weaker source than the feed; `GOS_REQUIRE_CHECKSUM=feed` rejects it.
- `gos self-update` always fails closed on checksum and attestation errors: the
  release `checksums.txt` must contain exactly one digest for `gos.sh`, the
  download must hash to it, pass `_gos_verify_release_attestation` (`gh
  attestation verify` pinned to
  `johnny4young/gos/.github/workflows/release.yml`; unavailable `gh`/session
  warns by default and aborts with exit `4` when `GOS_REQUIRE_ATTESTATION=1`),
  parse with `bash -n`, carry exactly one `GOS_VERSION`, and be newer than the
  running script. `install.sh` and `install.ps1` run before any `gos.sh` is
  trusted, so they carry their own copy of that verifier; tests keep the shell
  copy identical and the PowerShell error markers equal. `install.sh` also
  carries an identical `_gos_make_work_dir`. Both `install.sh` and
  `gos self-update` stage the replacement via `O_EXCL` `mktemp` in the
  destination directory with explicit `0755` permissions before atomic `mv`.
- `_gos_script_manager` decides who owns the running script (Homebrew, a system
  package manager, a git checkout, or nobody) for both `self-update` and
  `self-uninstall`; add new package-manager paths there. The two commands differ
  only for a script below a checkout's root: `self-uninstall` keeps it, because
  it deletes, while `self-update` and the `gos check` hint
  (`_gos_script_updater`) refuse only when git tracks it, so dotfiles in `$HOME`
  do not block updates. If git is missing or fails, including its
  `safe.directory` refusal, `self-update` proceeds.
- `gos self-uninstall` never removes files inside a git checkout (walking upward
  for `.git`), symlinks, Homebrew-managed paths, or system/package-managed
  directories, scopes cache cleanup to `go[0-9]*.*` while respecting active
  `.partial.lock` directories, and leaves managed Go toolchains untouched unless
  `--all` is passed.
- `gos install --from-file <archive>` skips the download but not the rules:
  an explicit `--sha256` is verified offline and counts as a trusted source for
  every checksum policy; otherwise the feed is consulted as usual and missing
  verification fails closed (exit `4`) unless `GOS_ALLOW_UNVERIFIED=1` is set.
  Local bytes are copied to private staging before hashing, pre-inspected for
  archive entry safety, and the staged binary must report the requested
  version/platform before cache promotion. An explicit local archive bypasses
  already-installed shortcuts to allow repair.
- `gos verify` re-runs `_gos_obtain_archive` for the installed version and
  compares every file the archive ships with the installed tree using bulk
  SHA-256 hashing; it refuses to report success without an actually verified
  official checksum. When `GOS_VERIFY=sumdb` is set, it also verifies the
  installed tree against `sum.golang.org` and `proxy.golang.org` (`h1:` dirhash
  plus byte-for-byte comparison, and no extra files under `bin/`, `src/`,
  `lib/` or `pkg/tool/`), recording `"sumdb": "verified"|"failed"` with a
  `"sumdb_error"` reason on failure, or `"skipped"` when unset. When verified,
  `"sumdb_signature"` is `"verified"`, or `"unchecked"` without a usable
  `python3`.
  Like installs, it snapshots cached archives before hashing; it downloads
  privately without writing shared cache entries or resumable partials
  (verification takes no mutation lock). `gos self-verify`
  fetches the `checksums.txt` of the running version's own release tag and uses
  the same `_gos_verify_release_attestation` helper (pinned to
  `johnny4young/gos/.github/workflows/release.yml`, honoring
  `GOS_REQUIRE_ATTESTATION=1`).
- All downloads are HTTPS-only across redirects with a TLS 1.2 floor and are
  bounded (`--max-time` for metadata, stall detection for archives).
- The PowerShell bootstrap's `-PackagePath` follows the same snapshot rule for
  local gos ZIP packages: copy into its temporary directory, hash that copy,
  and extract that copy. Copy or checksum failures happen before `Install-Payload`,
  preserving any existing installation. Its `finally` block removes the
  snapshot and staging on success or failure.

Version probes and activation checks use `GOTOOLCHAIN=local` to identify the
bundled binary without Go selecting or downloading a different toolchain. This
includes the GitHub Action's `go-version` and `go env` outputs (while bare
`go env GOTOOLCHAIN` is handled locally by Go itself without switching) and
`verify`'s choice of reference archive. A failed `go env` query leaves its action output empty
with a `::warning::`; only `cache-go: 'true'` makes a failed or empty `GOMODCACHE` or `GOCACHE`
fatal, and multi-line values always are, since outputs are written to `GITHUB_OUTPUT`.
The shared `_gos_go_version_of` probe clears `GOROOT` (so a stale export
cannot make a healthy binary fail), closes stdin, and applies activation's
`_gos_check_go_version`: a nonzero exit or malformed output yields no version. Activation,
rollback, local-archive identity checks, and `doctor` also share the
`_gos_run_go_version` boundary that clears `GOROOT` and closes stdin. When
`GOTOOLCHAIN` is unset in the environment, `doctor` also probes the managed
`go` with `_gos_run_go_env_gotoolchain` (`GOROOT='' GOTOOLCHAIN='' go env GOTOOLCHAIN </dev/null`)
so effective `go.env` / `go env -w` values like `auto` or `path` surface as a
warning. The probe override is scoped to each probe: `gos run` preserves the
caller's `GOTOOLCHAIN` setting unchanged, while `gos each` and `gos bisect`
default to `GOTOOLCHAIN=local` via `--toolchain <local/inherit>`.

## User-command execution

`_gos_exec_version_command` is the shared execution boundary for `gos run`,
`gos each`, and `gos bisect`. It takes an already resolved version directory and
the command's original arguments, unsets `GOROOT`, prepends that directory's
`bin` to `PATH`, restores exported caller `SHELLOPTS` (`errexit`, `nounset`,
`pipefail`) before `exec` when `SHELLOPTS` was exported, and uses `exec`. By
default it leaves `GOTOOLCHAIN` and other caller settings alone; `cmd_each` and
`cmd_bisect` opt into exporting `GOTOOLCHAIN=local` after caller-env restoration
via `_GOS_EXEC_FORCE_LOCAL_TOOLCHAIN=1`, set by `_gos_resolve_toolchain_policy`, when
their effective toolchain policy is `local` (default when `GOTOOLCHAIN` is
unset/local, or forced with `--toolchain=local`; an exported non-local
`GOTOOLCHAIN` with no flag is honored with a one-time stderr warning, and
`--toolchain=inherit` keeps the caller's environment untouched). It does not
resolve versions, install Go, parse child arguments, print progress, or own locks.

Process ownership stays with the callers:

- `cmd_run` resolves or installs the requested version, releases the mutation
  lock, and calls the helper directly. The command replaces gos without an
  extra wrapper process, owns stdout, and supplies the final exit status.
- `cmd_each` calls the same helper inside a separate subshell for each
  version. Its parent retains the original environment, collects the child's
  real exit status, continues after failures, and prints the summary. Under
  effective `local` toolchain policy, Go 1.21+ versions strictly older than the
  minimum from `_gos_find_go_min_version` are skipped; any failed version or an
  all-skipped run (zero commands executed) makes the aggregate exit status `1`.
  The minimum is the `go` directive (ignoring `toolchain`) of the applicable
  `go.work` or, without a workspace, of the nearest `go.mod`. A module's own line
  never counts in a workspace: `go` ignores unlisted modules, and Go 1.21+ rejects
  a listed one above `go.work`'s line on every version.
- `cmd_bisect` calls the same helper inside a separate subshell for each probed
  version across an ordered range, interpreting exit `0` as good, `125` as
  skip, `>= 126` as abort, and other non-zero codes as bad. Under effective
  `local` toolchain policy, an endpoint below that same minimum fails fast, and
  a midpoint below it is marked skipped without being installed or run.

`$GOS_VERSIONS_DIR/go<version>` carries no architecture, so one directory serves
every caller. With an explicit `GOS_ARCH`, `_gos_require_version_dir_arch` makes
these three commands refuse (exit 2) an installed version that reports another
architecture, or none; only `install`, `use`, and `latest` replace it. `cmd_each`
and `cmd_bisect` check every installed version they may run before the first user
command; `_gos_ensure_version_dir` repeats the check per version, again once it
holds the lock, and installs missing ones.

Keep the helper a normal function, rather than a subshell function: moving
the process boundary into it would change `run`'s replacement semantics. Bash
exports locals that shadow inherited exported names, including locals in callers.
For `run`/`each`/`bisect` only, entrypoint arrays scan past leading flags and
snapshot the Bash-imported exported values (via `compgen -e`, falling back to
`export -p` when unavailable) before any command locals exist. Before exec the helper unsets and re-exports each
snapshotted name as a scalar (dropping shadowing locals, arrays included) without
forking per variable, except readonly shell metadata and the intentional
PATH/GOROOT policy. GOS-owned configuration/state namespaces (`GOS_*`,
`_GOS_*`, `_gos_*`) are excluded: restoring internal cleanup paths while EXIT/TERM
traps remain armed could make an interruption delete caller-owned data. Their
manager-controlled values and cleanup lifecycle remain intact. The snapshot stays
in memory; no environment values are written or logged. The deterministic
`child-environment-cleanup.bash` regression injects TERM/INT during restoration and
requires caller data to survive with the original signal-derived status.
`tests/side-by-side.bash` covers PID replacement, exact argument forwarding,
environment isolation, signal-derived child status, and iteration after a
failed child. The existing platform exclusions and symlink capability probe
still apply.

## On-disk state

gos has no database; its state is the filesystem:

| Path | Role |
|---|---|
| `$GOS_INSTALL_DIR` | Active Go: a real directory (flat) or a symlink into the versions tree (side-by-side). |
| `$GOS_INSTALL_DIR.gos-rollback` | The previous installation, target of `gos rollback`. A dangling link here means its version was uninstalled (`gos prune --rollback` clears it). |
| `$GOS_INSTALL_DIR.gos-backup.<pid>`, `.gos-current.<pid>` | Transient slots of an activation in progress; crash residue if left behind (`gos status`/`doctor` report it; `gos prune --rollback` removes it only after the active binary successfully reports a recognizable local Go version). |
| `$GOS_INSTALL_DIR.gos-staging.<pid>`, `$GOS_VERSIONS_DIR/go<version>.gos-staging.<pid>` | Root-only container of a tree being prepared for a protected target. Left behind only by `SIGKILL`, a power loss or a failed `sudo rm -rf`: `gos status`/`doctor` report it, and `gos prune --rollback` and `gos self-uninstall --all` remove it without probing any Go, because it never holds recovery state. A container is reported as in use and never removed while the creator may hold either lock that can guard its path: `<target>.gos-lock` or `.gos-lock` in the same directory (one gos's install slot can be another's version directory). One that cannot be removed, or whose read-only tree cannot be locked, stays with a warning; it is not counted as removed and does not change the exit status of `prune`, `prune --json` or `self-uninstall --all`. |
| `$GOS_INSTALL_DIR.gos-lock/{pid,host}` | The activation-root mutation lock. |
| `$GOS_VERSIONS_DIR/.gos-lock/{pid,host}` | The shared side-by-side versions-tree mutation lock (acquired after `$GOS_INSTALL_DIR.gos-lock`, released first). |
| `<resolved gos script>.gos-lock/{pid,host}` | The path-scoped self-update lock. |
| `$GOS_VERSIONS_DIR/go<version>/` | Installed versions in side-by-side mode. |
| `$GOS_VERSIONS_DIR/go<version>.gos-backup.<pid>` | Transient backup of a version directory being replaced in place; crash residue if left behind (`gos status`/`doctor` report it, `gos list --installed` ignores it, and `gos prune --rollback` removes it only when its matching `go<version>` has `VERSION`, `src` and `pkg` and its `bin/go` reports a valid local version). |
| `$GOS_CACHE_DIR/go*.tar.gz`, `go*.zip`, `*.partial`, `*.partial.*`, `*.partial.lock` | Verified archive cache, resumable partial downloads, per-archive partial locks, and temporary cache publication files (also reclaimed by prune). |
| `$GOS_CACHE_DIR/feed-default.json`, `feed-all.json` | Discovery feed cache. |
| `./.go-version` | Written by `gos pin`, read (with `.tool-versions`, `go.work`, and `go.mod`) by `gos use`, `gos run --`, `gos status`, `gos doctor`, and the auto-switch hook. |

Invariant, enforced by `tests/workflows.bash`: every function that writes under
`GOS_CACHE_DIR` has a matching reclaim in `cmd_prune`.

## Output contracts

- stdout is data; stderr is diagnostics. Errors are `Error: ...` on stderr;
  warnings are `Warning: ...` on stderr. Exit 1 is a generic failure; 2 is
  invalid arguments/configuration, 3 a download/feed failure, 4 a verification
  failure, 5 a blocking mutation lock, and 6 a `sudo` failure or absence when
  writing the mutation lock or its parent directory. `gos each` keeps exit 1
  when any version fails; `gos run` passes through its child command's exit status.
- Text gos did not write (manifests, paths, arguments, lock files) may hold
  terminal escapes. The shared printers mask it with `_gos_printable`; a direct
  `printf` or `echo` of such text must call it too. Data on stdout (`which`,
  `env`, JSON) keeps the exact value. Do not run `${text//...}` on text of any
  length: Bash 3.2 takes minutes on a few kilobytes.
- `--json` (leading or per command) is the stable machine contract for the
  commands listed in `gos help`; fields are only ever added. Every document is
  described by a JSON Schema in `docs/schema/` and `tests/json-schema.bash`
  validates the real outputs against them. Failures print
  one `{"error":{"code":"usage|network|verification|lock|permission|failure","message":"..."}}`
  document. Doctor retains its diagnostic report and exit 1 for problems;
  invalid doctor arguments still produce a usage error document.
- `_gos_fail` records a class in the parent process and the EXIT trap promotes
  generic status 1 after cleanup. A classified failure inside a subshell cannot
  update its parent: fetch/classify before pipelines or substitutions. Handled
  validator probes (doctor) must isolate their state instead. Recognize JSON
  before preflight, but never scan child arguments of `run` or `each`.
- Bare `gos` is an offline three-line status, including an explicit Project
  line when no manifest is found. `gos help` remains the full command listing.
- Install progress goes to stdout for `install`/`latest`/`use`, and to stderr
  under `--json` (for `install`/`latest`/`use`/`rollback`) or for `run`/`each`,
  whose stdout belongs to the command they run.
- Color and progress bars appear only on a TTY and never under `--json`,
  `NO_COLOR`, `GOS_NO_COLOR=1`, or `TERM=dumb`.

## The test harness

The suites in `tests/` are hermetic: each builds a directory of fake `curl`,
`sha256sum`, `tar`, `go`, `mv`, `sudo`, ... on `PATH` and drives `gos.sh`
through the CLI. `scripts/run-tests.bash` discovers every tracked
`tests/*.bash` (the `lib*.bash` files are shared helpers, not suites), reads
each suite's `# gos-suite:` header for its per-OS rules, and runs them in
parallel; adding a suite is adding a file. The CLI feature suites (`cli-*`,
`install-cache`, `lock-rollback`, `doctor-status`, `project-env`,
`feed-check`, `self-update`, `side-by-side`, `unit-versions`, `downloaders`,
`property-versions`) share
`tests/lib-features.bash`, whose `run_gos` also runs cases with a restricted
`PATH` exposing only `jq`, only `python3`, or neither. CI requires both
parsers; local runs report unavailable parser cases explicitly.
Environment-dependent skips inside a suite go through `skip_assertion`
(`tests/lib.bash`), which records a per-suite marker the runner supplies; a
suite that exits 0 with recorded skips is reported as partial, not passed,
and fails the run only under `--fail-on-partial`.
`tests/install-transaction.bash` injects rename and removal
failures, and kills gos between the two renames of a rollback, to prove the
saga above. `tests/workflows.bash` asserts repository invariants (pinned
actions, job timeouts, CI concurrency groups, generated surfaces, doc
fragments). Outside the suites, the nightly canary workflow checks the live
go.dev, sum.golang.org, and proxy.golang.org endpoints, and the `action` job in
CI installs a real Go from go.dev.

`tests/windows-lifecycle.ps1`, invoked by the PowerShell installer suite, covers
shared-directory ownership, legacy installs, invalid receipts, link refusal,
staging/backup/publication/receipt failures, recovery preservation, and PATH
idempotency. PATH tests use a registry substitute on every host and a disposable
HKCU key on Windows, never the user's `Environment` key.

`scripts/validate-local.bash` runs everything CI runs with the `bash` on `PATH`;
`--strict` fails when an optional tool CI requires is missing locally.

## Bash 3.2 rules

macOS ships bash 3.2, and the `Bash 3.2 compatibility` CI step runs the suites
with upstream 3.2 built on Linux, so:

- no `mapfile`/`readarray`, `declare -A`, `${var^^}`/`${var,,}`, `local -n`,
  `|&`, or `globstar`;
- expand a possibly-empty array as `${arr[@]:+"${arr[@]}"}` (a bare
  `"${arr[@]}"` is an unbound-variable error under `set -u`);
- never `local x=$(cmd)`: the `local` masks the exit status;
- keep regexes in a variable and match with `[[ $s =~ $pattern ]]` under
  `local LC_ALL=C`;
- upstream 3.2, unlike Apple's build, ignores `set -e` when a `( ... )` or a
  pipeline ending in a loop or group fails: read from a here-string, or save
  `$?` right after `)` and check it (`( ... ) || ...` disables `set -e` inside);
- guard every command substitution whose failure matters
  (`x=$(cmd) || x=""`), since `set -e` aborts on a failing assignment;
- prefer parameter expansion over `dirname`/`basename`/`grep` in code that runs
  per prompt or per directory level.

Portability beyond bash: no `sort -V`, `grep -P`, `sed -i`, `readlink -f`, or
`find -printf`; `stat` is probed GNU-first then BSD.

## Active maintenance

[BACKLOG.md](BACKLOG.md) owns remaining work. This document describes contracts,
not a second task list.

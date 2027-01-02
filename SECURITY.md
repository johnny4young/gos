# Security Policy

## Supported Versions

Security fixes are released for the latest published `gos` version. Older
versions are not backported; users should upgrade to the newest release when a
fix is published.

The `main` branch can contain unreleased fixes, but stable installs should use
GitHub release assets unless a maintainer asks you to test an unreleased change.

## Reporting a Vulnerability

Use GitHub Security Advisories for private vulnerability reports:

https://github.com/johnny4young/gos/security/advisories/new

Do not open public issues for sensitive reports, exploit details, private
tokens, or machine-specific paths that should not be disclosed. If GitHub does
not allow you to open a private advisory, contact the maintainer through GitHub
with a short request for a private channel and leave technical details out of
the public message.

Useful reports include:

- affected `gos` version or commit
- operating system, shell, and install method
- exact command that triggered the issue
- expected behavior and observed behavior
- minimal reproduction steps
- whether the issue can modify files outside the intended install paths

Best-effort response targets:

- acknowledge the report within 7 days
- confirm impact and affected versions before public disclosure
- publish a fix, mitigation, or status update within 14 days when practical
- credit reporters in the release notes unless they prefer to stay anonymous

## Security Scope

In scope:

- `gos.sh`
- `install.sh`
- `install.ps1`
- Windows packaging shims and uninstall scripts
- release workflow behavior
- checksum and archive extraction logic
- documentation that could direct users to unsafe install paths

Out of scope:

- vulnerabilities in Go itself; report those to the Go security team
- vulnerabilities in GitHub, Homebrew, Chocolatey, Winget, Git Bash, WSL, or
  PowerShell
- issues that require a user to intentionally run modified scripts from an
  untrusted fork

## Trust Model

`gos` installs official Go toolchains from `https://go.dev/dl/`. It does not
build Go from source and does not mirror Go archives.

For Go toolchain installs:

- `gos latest` reads the default Go downloads feed.
- `gos install <version>` checks the small default Go downloads feed first and
  escalates to the full feed (`include=all`) when an older pinned version is not
  present there, so older versions still resolve published SHA256 metadata.
- When checksum metadata and a local SHA256 tool are available, `gos` verifies
  the downloaded archive before replacing the active Go installation.
- When feed metadata cannot be parsed (no `jq`/`python3`) or the feed lookup
  fails, `gos` falls back to the archive's published `.sha256` companion file
  on the same download host before giving up on verification. Note that this
  fallback shares the archive's trust boundary (same origin), so it protects
  against corruption but not against a compromised download host; the feed
  metadata path is the stronger, cross-origin check and satisfies
  `GOS_REQUIRE_CHECKSUM=1` preferentially.
- `GOS_DOWNLOAD_MIRROR` only changes where archive bytes are downloaded from.
  Version and checksum metadata always come from `go.dev`, and mirror
  downloads fail closed when no official checksum is available or no local
  SHA256 tool exists — a mirror can therefore deny service but cannot serve
  tampered archives undetected. A value with a query, fragment, whitespace or
  control byte is rejected with exit `2` before an archive is requested, and
  neither that error nor `gos doctor` prints the URL. Credentials in the mirror
  URL are accepted but visible to other local users in `ps`; with `curl`,
  `netrc-optional` in your own `~/.curlrc` with a `machine` entry in `~/.netrc`
  avoids that.
- `gos self-update` downloads the latest released `gos.sh` over HTTPS,
  verifies it against the release `checksums.txt` manifest, verifies its GitHub
  release build attestation with `gh attestation verify` pinned to
  `johnny4young/gos/.github/workflows/release.yml` when `gh` is available
  (aborting on verification failure, or also when `gh` is unavailable under
  `GOS_REQUIRE_ATTESTATION=1`), syntax-checks it, and only then replaces the
  running script. It refuses to overwrite a script managed by Homebrew or a
  system package manager, in the root of a git checkout, or tracked by one.
- Cached archives and completed downloads are snapshotted into private staging
  before hashing; extraction uses that same verified snapshot even if a shared
  cache entry changes. Cache publication uses a temporary sibling and atomic
  rename, so a failed copy preserves the previous entry and publication does
  not write through a file symlink. Non-regular resumable paths are bypassed.
- Checksum verification is **fail-closed by default**: when checksum metadata
  or a local SHA256 tool (`sha256sum`, `shasum`, BSD `sha256 -q`, or NetBSD
  `cksum -a sha256 -q`) is unavailable — including `--from-file` without
  `--sha256` offline — `gos` aborts with exit `4` instead of installing
  unverified bytes. Operators can opt out explicitly for exceptional cases with
  `GOS_ALLOW_UNVERIFIED=1` (disallowed alongside `GOS_REQUIRE_CHECKSUM`, and
  never honored by `GOS_DOWNLOAD_MIRROR`, `gos verify`, or `gos self-update`).
- `GOS_REQUIRE_CHECKSUM=1` remains supported as explicit strict enforcement
  (including making unpinned `install.sh`/`install.ps1` runs fail closed).
  `GOS_REQUIRE_CHECKSUM=feed` is stricter: the digest must come from the
  go.dev downloads feed (cross-origin from the archive host), and the
  same-origin `.sha256` fallback is rejected.
  `install.sh` honors the same variable for its own release-pinned check.
- `GOS_VERIFY=sumdb` adds independent verification for Go 1.21+ toolchains
  against the Go checksum database (`sum.golang.org`, overridable via
  `GOS_SUMDB_URL`) and Go module proxy (`proxy.golang.org`, overridable via
  `GOS_GOPROXY_URL`, unaffected by `GOS_DOWNLOAD_MIRROR`). After a downloaded
  archive is extracted (before activation, caching, or the `--from-file`
  `go version` probe), or during `gos verify`,
  `gos` fetches the `h1:` dirhash over HTTPS from `GOS_SUMDB_URL` for
  `golang.org/toolchain@v0.0.1-go<version>.<os>-<arch>`, downloads and safely
  inspects the module zip (rejecting case-insensitive duplicate entries and
  zips or contents over Go's 500 MiB module limit) in private temporary
  staging, verifies its computed
  `dirhash.Hash1` (`h1:`) digest against the sumdb record, rejects unexpected
  symlinks and unexpected files under `bin/`, `src/`, `lib/` and `pkg/` (only
  `pkg/tool/` during `gos verify`), and compares every file in the verified
  module zip byte-for-byte against the staged or installed tree (mapping
  `_go.mod` back to `go.mod`). Versions already on disk are activated without
  a new check; run `gos verify` for them. Only file contents in the module zip
  are covered: file modes, and `misc/` helpers such as `go_js_wasm_exec` on
  Go 1.21-1.23, rely on the archive checksum alone. Any missing tool,
  pre-1.21 version, fetch error, hash mismatch, or file discrepancy aborts
  fail-closed with exit `4`; `python3` is the exception described next.
- With a working `python3`, `GOS_VERIFY=sumdb` also checks the Ed25519 signature
  of the response against the `sum.golang.org` key built into `gos`, and a
  Merkle inclusion proof that the record is in the signed tree, with tiles from
  `GOS_SUMDB_URL`. A missing or invalid signature or proof exits `4`, so a
  database signed with another key and a mirror without `/tile/` are rejected.
  Without a working `python3`, `gos` says that the signature was not checked
  and the hash relies on HTTPS to `GOS_SUMDB_URL`;
  `GOS_REQUIRE_SUMDB_SIGNATURE=1` exits `4` instead. `gos` looks for `python3`
  from `/`, so a version pinned only in the current directory is not used. `gos`
  does not check the database's second signature (ML-DSA-44), which recent Go
  releases also require, or that the tree is consistent between runs.
- For `~/.netrc`, a `GOS_SUMDB_URL` or `GOS_GOPROXY_URL` on `sum.golang.org`,
  `sum.golang.google.cn`, or `proxy.golang.org` counts as public whatever its
  letter case, port, path, or trailing dot. A host written with anything but
  ASCII letters, digits, `.`, `_`, and `-` (or a bracketed IPv6 address) never
  gets it, so name an internationalized host in punycode.
- `GOS_SUMDB_URL` and `GOS_GOPROXY_URL` reject an embedded user, password, or
  token with exit `2` before any network access, without printing it: it would
  be visible to other local users in the `curl` or `wget` command line. Private
  endpoints authenticate through `~/.netrc`. `gos` turns it on only for
  `GOS_SUMDB_URL` and `GOS_GOPROXY_URL` endpoints changed from the public
  defaults (`curl --netrc-optional`, or `wget`'s default). Direct requests to
  anything else, such as `go.dev`, `GOS_DOWNLOAD_MIRROR` or
  `proxy.golang.org`, run `wget` with `-e netrc=off` and do not ask `curl` to
  read it. A redirect from a custom endpoint keeps it on, so prefer `machine`
  entries over `default`. `netrc-optional` in your own `~/.curlrc` still applies
  to every `curl` request, which is how a mirror that needs netrc credentials
  works with `curl`.
- Go replacement is transactional: the new archive is staged, verified,
  activated, and rolled back if activation fails.

For `gos` installer assets:

- The recommended macOS/Linux/Git Bash install path downloads
  `https://github.com/johnny4young/gos/releases/latest/download/install.sh`.
- Release `install.sh` is patched with the expected `gos.sh` SHA256 before
  publication, and does not turn `~/.netrc` on for its downloads.
- Release `install.ps1` is patched with the expected `gos-windows.zip` SHA256
  before publication.
- The Windows bootstrap stages its owned files before publication and keeps
  backups until replacement completes. Caught publication failures restore
  the previous files; failed restoration retains and reports recovery copies.
- Windows uninstall validates a fixed allowlist in `.gos-owned-files`, never
  arbitrary paths, and removes the directory only when empty. Unrecognized
  targets, linked directories, and linked/non-file owned entries are refused.
  Legacy installs are recognized by their gos scripts; their generic `LICENSE`
  is not claimed. Ownership checks prevent accidental deletion, not changes
  by an attacker who can already edit the installation and its receipt.
- Local PowerShell `-PackagePath` archives are copied into the installer's
  temporary directory before hashing. Verification and extraction use that
  same snapshot, which is removed on success or failure. The source archive
  is left in place, and checksum requirements still follow `-ExpectedSha256`
  and `GOS_REQUIRE_CHECKSUM`.
- `checksums.txt` is published with `gos.sh`, `install.sh`, `install.ps1`, and
  `gos-windows.zip`, alongside the Sigstore attestation bundles
  (`gos-assets.sigstore.json` and `checksums.txt.sigstore.json`). Published
  releases are immutable so their tags and assets cannot be modified after
  publication.
- Release assets and `checksums.txt` receive GitHub artifact attestations.
  Verify one before trusting it, with the GitHub CLI:

  ```bash
  gh attestation verify install.sh --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners
  gh attestation verify install.ps1 --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners
  gh attestation verify gos.sh --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners
  gh attestation verify gos-windows.zip --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners
  gh attestation verify checksums.txt --repo johnny4young/gos --signer-workflow johnny4young/gos/.github/workflows/release.yml --deny-self-hosted-runners
  ```

  Without a `gh auth login` session, set `GH_HOST=github.com`, or add
  `--bundle gos-assets.sigstore.json` (`checksums.txt.sigstore.json` for
  `checksums.txt`) with the bundle attached to releases after v1.13.0. Fully
  offline, also pass `--custom-trusted-root` with a file saved from
  `gh attestation trusted-root`.
- Each installer check proves something different:
  - The SHA256 pinned in a release installer detects a damaged download. It does
    not detect a replaced release, because the installer comes from that release.
  - When `gh` is available, `install.sh` and `install.ps1` verify that the release
    workflow built the downloaded `gos.sh` or `gos-windows.zip`. A failed check
    aborts. An unavailable one (no `gh`, no `attestation` support, a network error)
    prints a warning, or aborts with `GOS_REQUIRE_ATTESTATION=1`. Any other `gh`
    error counts as failed, including a `gh` that cannot load Sigstore's trust
    root: it reports genuine and tampered files alike. Update that `gh`, or allow
    access to `tuf-repo-cdn.sigstore.dev` and `tuf-repo.github.com`. A replaced
    installer can leave this check out.
  - Verifying the installer before running it is the strong check.
  - None of them proves that it is the newest release: compare the tag inside the
    installer with the releases page.
- `gos self-verify` automates the attestation check for the running script: it compares
  its SHA256 with the `checksums.txt` of its own release and runs
  `gh attestation verify` pinned to
  `johnny4young/gos/.github/workflows/release.yml` on a GitHub-hosted runner
  when the GitHub CLI is available. The pin names the workflow file, not the
  branch or tag it ran from. Set `GOS_REQUIRE_ATTESTATION=1` to fail closed (exit `4`) in both
  `gos self-update` and `gos self-verify` when attestation verification is
  unavailable. `gos verify` re-checks an installed Go tree file by file against
  the official archive.
- The Homebrew tap publish step pins GitHub's SSH host keys, fetched over
  TLS from the GitHub meta API (an independent trust channel), instead of
  trusting the first key the SSH connection presents.

Raw `main` installer URLs are a development channel. They are useful for testing
unreleased changes, but they intentionally do not provide the same
release-pinned checksum path as published release assets.

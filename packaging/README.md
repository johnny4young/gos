# Packaging

`gos` is designed to be easy to install and keep current through the channel a
developer already uses. Homebrew is the active package-manager channel today.
PowerShell is the first-class Windows installer path, and Chocolatey/Winget
metadata stays here as a follow-up distribution layer over the same Windows
release asset.

## Channel Status

| Channel | Status | Notes |
|---|---|---|
| GitHub release installer | Active | Canonical `curl | bash` path for stable releases. |
| Homebrew | Active | Updated by the release workflow through the central `johnny4young/homebrew-tap` tap. |
| PowerShell | CI-validated | Release workflow publishes `install.ps1` and `gos-windows.zip` as the canonical Windows install path. |
| Chocolatey | Draft, not published | Metadata wraps the Windows release asset and is updated by release automation; nothing is submitted to chocolatey.org yet. |
| Winget | Draft, not published | Metadata consumes the Windows release asset and is updated by release automation; no `winget-pkgs` submission yet. |
| AUR | Draft, not published | `packaging/aur/PKGBUILD` packages the release source tarball for Arch Linux; the `update-aur` release job keeps it in sync in this repository, and nothing is pushed to the AUR git remote until the channel is launched. |
| Dev Container Feature | Pending first release | `packaging/devcontainer/src/gos/` publishes `ghcr.io/johnny4young/gos/gos:1` via `publish-devcontainer-feature` on stable releases. |

Do not advertise `choco install gos`, `winget install johnny4young.gos`,
`yay -S gos`, or `ghcr.io/johnny4young/gos/gos:1` in the public README until
the packages have been accepted by (or pushed to and made public in) their
registries.

## Arch Linux (AUR)

`packaging/aur/` holds a versioned `PKGBUILD` plus its generated `.SRCINFO`. The
package installs `gos.sh` to `/usr/bin/gos`, the three shell completions to their
standard vendor directories, the `gos.1` man page, and the MIT license.

The channel is prepared but not launched: skip the publish step below until it
is. Bumping is automated by the `update-aur` release job; publishing is a
manual maintainer step (the AUR accepts a package the moment it is pushed;
there is no review queue):

1. Run `scripts/update-aur.bash X.Y.Z` after the GitHub release exists. It
   downloads the tag's source tarball, computes its sha256, and rewrites
   `pkgver`, `pkgrel=1`, `source`, and `sha256sums` in both `PKGBUILD` and
   `.SRCINFO` (pass the digest as a second argument to skip the download).
2. `tests/packaging.bash` guards that the two files agree and that every
   packaged path exists; the `AUR Sync` CI check confirms that `pkgver` matches
   the latest published release.
3. Push to the AUR remote from a checkout of `ssh://aur@aur.archlinux.org/gos.git`
   (requires an AUR account with an SSH key on file).

## Dev Container Feature

`packaging/devcontainer/src/gos/` contains the official Dev Container Feature
(`devcontainer-feature.json`, `install.sh`, `README.md`) alongside its
`@devcontainers/cli` test suite in `packaging/devcontainer/test/gos/`.

- **Automated publishing**: `scripts/update-packaging.bash` bumps
  `devcontainer-feature.json` to match `GOS_VERSION` during `version-bump`, and
  the `publish-devcontainer-feature` job in `.github/workflows/release.yml`
  publishes `ghcr.io/johnny4young/gos/gos:1` (plus `:1.Y` and `:1.Y.Z`) to GHCR
  on stable releases using `GITHUB_TOKEN` (`packages: write`).
- **Version-lock trade-off**: OCI feature versions are immutable once published.
  Because the feature version tracks `GOS_VERSION`, shipping a fix to the
  feature's own `install.sh` requires cutting a `gos` patch release.
- **`PATH` ordering trade-off**: `containerEnv.PATH` prepends
  `/usr/local/gos/go/bin` so non-root devcontainer shells override any distro
  `/usr/bin/go` (matching official Dev Container Go features). When `gosHome`
  is owned by a non-root `_REMOTE_USER` (`<uid>:gos`), `/etc/profile.d/gos.sh`
  appends `${GOS_HOME}/go/bin` for UID `0` login shells instead of prepending
  it ahead of `/usr/bin`, preventing non-root shadowing of system binaries for
  `root` login shells.
- **One-time post-first-release maintainer steps**:
  1. In GitHub Packages, switch `ghcr.io/johnny4young/gos/gos` visibility from
     Private to **Public** and verify an unauthenticated OCI pull.
  2. Add the `### Dev Containers` snippet to the root `README.md` (and remove
     the unpublished-feature guard in `tests/workflows.bash`).
  3. Optionally register `ociReference: ghcr.io/johnny4young/gos` in
     `devcontainers/devcontainers.github.io`'s `_data/collection-index.yml` so
     the feature appears on `containers.dev/features`.

## Maintenance Rules

- Package metadata must never point at stale historical release assets.
- Package metadata must never contain placeholder checksums.
- The Windows release asset must contain `gos.sh`, `gos.cmd`, and
  `uninstall.ps1`.
- `install.ps1` must verify the Windows package SHA256 when patched by the
  release workflow, and its build attestation when `gh` is available.
- Chocolatey downloads must use GitHub release assets, not raw branch URLs.
- Chocolatey and Winget use the dedicated Windows release asset before they are
  submitted for publication.
- Release automation updates GitHub assets, Homebrew, Chocolatey, Winget,
  README status, and changelog links from the same version where applicable.

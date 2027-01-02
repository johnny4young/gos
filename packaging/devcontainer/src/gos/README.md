# gos (Dev Container Feature)

Installs [`gos`](https://github.com/johnny4young/gos), a single-script Go version manager, from release-pinned GitHub assets with mandatory SHA-256 checksum verification (`GOS_REQUIRE_CHECKSUM=1`), optional cryptographic attestation verification, and optional Go pre-installation.

## Usage

```json
{
  "image": "mcr.microsoft.com/devcontainers/base:debian",
  "features": {
    "ghcr.io/johnny4young/gos/gos:1": {
      "goVersion": "latest"
    }
  }
}
```

## Options

| Option | Type | Default | Description |
|---|---|---|---|
| `version` | string | `"latest"` | `gos` release version to install (`"latest"` or SemVer `>= 1.12.0`; `>= 1.14.0` when `requireAttestation` is `true`). |
| `goVersion` | string | `"none"` | Optional Go version to pre-install during image build (`"none"`, `"latest"`, or `X.Y[.Z]`, e.g. `"1.25"`). |
| `gosHome` | string | `"/usr/local/gos"` | Side-by-side root directory (`GOS_HOME`) for managed Go installations and cache. |
| `requireAttestation` | boolean | `false` | Require cryptographic build attestation verification via `gh` against the release Sigstore bundle. |

## Version Floors

- `version` must be `"latest"` or `>= 1.12.0` (Unix `GOS_HOME` support was introduced in `1.12.0`).
- When `requireAttestation` is `true`, `version` must be `"latest"` or `>= 1.14.0` (release Sigstore bundles `gos-assets.sigstore.json` were introduced in `1.14.0`) and `gh` must be on `PATH` (for example via `"ghcr.io/devcontainers/features/github-cli:1": {}`).

## Custom `gosHome` and Environment Behavior

`devcontainer-feature.json` sets static `containerEnv`:

```json
{
  "GOS_HOME": "/usr/local/gos",
  "PATH": "/usr/local/gos/go/bin:${PATH}"
}
```

When `gosHome` is customized (for example `"/opt/gos"`), the installer symlinks `/usr/local/gos` to the custom directory and writes `/etc/profile.d/gos.sh` exporting `GOS_HOME` and adding `${GOS_HOME}/go/bin` to `PATH` (prepended for non-root users and root-owned installs; appended after `/usr/bin` for `root` login shells when `gosHome` is writable by a non-root user). Non-login processes (`postCreateCommand`, `docker exec`) resolve `go` immediately via `/usr/local/gos/go/bin`, while login shells (`bash -lc`, `sh -lc`) export the exact custom `GOS_HOME` value.

## Verification & Permissions

- Downloads always use HTTPS/TLS 1.2+ from GitHub release assets (never raw `main`).
- `install.sh` and any pre-installed Go toolchain always run with `GOS_REQUIRE_CHECKSUM=1`.
- With `requireAttestation: true`, both `install.sh` and the installed `/usr/local/bin/gos` are verified against the release's `gos-assets.sigstore.json` bundle using `gh attestation verify --bundle` (works with or without `GH_TOKEN`/`GITHUB_TOKEN`).
- For non-root `_REMOTE_USER` containers, `gosHome` is owned by `<remote_uid>:gos` with setgid group-writable directories (`0775` / `g+s`, never world-writable), preserving passwordless `gos install`/`use`/`uninstall`/`prune` across Linux `updateRemoteUserUID` remapping.

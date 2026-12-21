# Active maintenance backlog

Reviewed 2026-12-21 against main `4687a96` (tracked publicly in [#115](https://github.com/johnny4young/gos/issues/115)).
This file is the one active repository backlog. Move completed items to the changelog
or a linked merged PR; do not keep a second checklist in architecture or audit docs.

## Evidence-driven resilience work

- Add failure-injection coverage for shared versions roots used by different
  activation roots. Shared cache `.partial` downloads are guarded by per-archive
  `.partial.lock` directories; mutation locks remain scoped to the activation
  path, so record supported versions-tree sharing semantics before changing lock
  ownership.

*(Repeated/interrupted repair coverage and post-validation termination/cleanup residue handling moved to `CHANGELOG.md` under `#115` PR 1.)*

## Keep, do not duplicate

Keep the single Bash distribution, command/env manifests and generated surfaces,
JSON schemas, Windows ownership receipts, canary/release checks, security guidance,
and changelog history. Do not remove portable branches or fixture helpers based
only on low textual reference counts. This audit found no proven unused production
function suitable for deletion.

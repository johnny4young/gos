# Active maintenance backlog

Reviewed 2026-12-21 against main `5b5659a` (tracking issue [#115](https://github.com/johnny4young/gos/issues/115) closed across PR #116 and PR 2).
This file is the one active repository backlog. Move completed items to the changelog
or a linked merged PR; do not keep a second checklist in architecture or audit docs.

## Evidence-driven resilience work

*(No open items — shared `GOS_VERSIONS_DIR` locking, repeated/interrupted repair coverage, and post-validation termination/cleanup residue handling were completed under [#115](https://github.com/johnny4young/gos/issues/115) and moved to `CHANGELOG.md`.)*

## Keep, do not duplicate

Keep the single Bash distribution, command/env manifests and generated surfaces,
JSON schemas, Windows ownership receipts, canary/release checks, security guidance,
and changelog history. Do not remove portable branches or fixture helpers based
only on low textual reference counts. This audit found no proven unused production
function suitable for deletion.

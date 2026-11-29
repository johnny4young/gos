# Active maintenance backlog

Reviewed 2026-10-09 against main `dc3c7865da4d752f1db413c03e3586d1f06b064c`.
This file is the one active repository backlog. Move completed items to the changelog
or a linked merged PR; do not keep a second checklist in architecture or audit docs.
The GitHub open-issue and open-PR lists were empty at this inspection.

## Evidence-driven resilience work

- Add failure-injection coverage for shared versions/cache roots used by different
  activation roots. Current mutation locks are scoped to the activation path;
  record supported sharing/concurrency semantics before changing lock ownership.
- Broaden activation failure tests to repeated/interrupted repair, without
  weakening checksum or rollback protection.
- Extend fault injection around cleanup failures and termination after validation;
  distinguish preserved recovery residue from success and verify retry behavior.

## Keep, do not duplicate

Keep the single Bash distribution, command/env manifests and generated surfaces,
JSON schemas, Windows ownership receipts, canary/release checks, security guidance,
and changelog history. Do not remove portable branches or fixture helpers based
only on low textual reference counts. This audit found no proven unused production
function suitable for deletion.

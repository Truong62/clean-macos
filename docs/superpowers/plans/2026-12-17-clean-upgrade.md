# Clean upgrade implementation plan

**Goal:** Deliver the approved Clean workflows with a shared conservative deletion boundary, tested UI integration and signed release.

**Architecture:** Keep existing SwiftUI/SwiftPM and Rust scanner. Specialized services own their fresh-state checks; CleanerService owns filesystem Trash and identity boundaries. UI does not execute shell deletion.

**Tech stack:** Swift, SwiftUI, Swift Testing, Rust, Sparkle.

## Execution

- [x] Baseline/toolchain recorded; initial baseline stopped before unsafe fixture cleanup. Final supported suite passed 806 Swift and 45 Rust tests; one media timing assertion under concurrent screenshots is documented in the verification report.
- [x] Engine worker: tests in CleanBoundaryTests.swift demonstrate retained swapped targets and rejected ancestor symlinks before modifying Cleaner.swift. Add scan identity to Artifact in Models.swift, preserve it across CLI/UI, route filesystem actions through validated Trash, refuse unsafe privileged shell fallback, separate moved bytes from removed bytes.
- [x] Model/worktree worker: fixture-first tests in CleanAIModelsTests.swift and CleanWorktreesTests.swift; add focused service files. Test new references after scan, shared blobs, dirty/unpushed/ignored data, Git operations and unavailable process evidence. No automatic selection.
- [x] File/system worker: fixture-first CleanFileActionsTests.swift and CleanSystemStorageTests.swift; add verified move/hash/iCloud actions and typed supported-system commands. Test copy corruption, source replacement, conflicting/cloud state, backup activity and changed snapshot/runtime state. Replace old snapshot bypass.
- [x] Root integration: tests in CleanDiskActionsTests.swift assert review items never enter select-all and always require confirmation even if preference off. Wire specialized sections into CleanDiskView, preserve root selection, provide explicit per-item confirmation and result/error microtext. Update CleanResultsView for moved versus observed free space. Add large-file duplicate, destination picker and iCloud actions with selection snapshots and single-operation busy gates.
- [x] Root review: inspect all new destructive call sites, injected defaults, timeouts, cancellation, source identity retention, symlink handling, manual selection and retries. Independent worker reviews final integration after implementation.
- [x] Verification: run focused tests, then `make test-clt`, release build, signed app validation, fixture-backed UI preview and CLI help smoke checks. Fix failures before publication. No real user-data cleanup test.
- [x] Release: check latest remote version and unchanged upstream; increment project.yml marketing/build, package via scripts/package.sh, verify exact signed DMG length/signature, publish GitHub release and matching docs/appcast.xml, verify remote asset/feed.
- [x] Cleanup: inventory only MacKit generated dev outputs; remove confirmed obsolete local builds after release verification. Preserve active processes/builds, source, preferences, signing material and latest release. Record exact removed paths and recovered bytes.
- [x] Update brain with final version, architecture/safety decisions, verification limits and release link; run brain lint; report in current thread.

## UI decisions

Keep Clean as the entry point. Add purpose navigation for caches, projects/worktrees, AI models, large files, applications and system storage. Use regular/bold, four text sizes, neutral plus blue, no animated transitions, pills or decorative borders. Every operation shows consequence and failure state. Existing unrelated screens stay out of scope.

## Acceptance

All new services reachable from Clean; no successful deletion result for a retained/changed target; no shared model blob removal while referenced; no automated removal of worktree local data; no Trash bytes claimed as free disk space. System-managed commands require fresh review and verified absence. Release is complete only when both signed asset and served appcast match.

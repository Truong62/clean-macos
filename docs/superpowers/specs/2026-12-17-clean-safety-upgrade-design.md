# MacKit Clean upgrade

Status: approved by the user on 2026-12-17. Implementation, review, deep tests, release and obsolete development-build cleanup authorized.

## Objective

Bring the useful Purge cleanup flows into MacKit's Clean tab, with shared safety behavior for UI and CLI, deep regression tests, review, a signed Sparkle release and cleanup of obsolete local development builds. The user approved this scope and authorized release and development-build cleanup.

## Existing implementation

MacKit has CleanPolicy tiers safe/system/review/manual, CleanInventory, CleanerService and dedicated tests. CleanerService directly removes files and directory contents. Privileged deletion stages a shell script with rm -rf; privileged Trash uses mv and chown. Existing callers and retries must be audited before replacing behavior. Current checkout is clean at release v1.0.69, commit 13547df.

## Recommended scope

1. Shared deletion boundary: revalidate path components, ownership, source identity, live usage and policy immediately before each action, including retries. Unknown safety evidence refuses the action. Preserve partial results and cancellation. Never substitute privilege escalation for a policy refusal.
2. Recoverable cleanup: use Trash for selected data and project artifacts where supported; distinguish moved-to-Trash bytes from permanently removed bytes and observed disk-space changes. Do not empty Trash. Keep explicit handling for system-managed cleanup commands.
3. Developer cleanup: recognize rebuildable artifacts with project markers and runtime pins; retain active projects and worktrees. Registered worktrees require manual review, no unpushed work and no active session evidence. Ignored local files must be disclosed and protected by a conservative policy. Do not equate Git cleanliness with an unused Orca session.
4. AI models: known-store discovery, manual review and fresh ownership/reference checks immediately before deletion. Shared Ollama blobs must remain if referenced by any retained model. Unknown model layout is not safe cleanup.
5. Large files: manual review, verified duplicate groups, copy-and-verify move to another local volume, and iCloud local-download eviction only after fresh upload/conflict/open-file checks. Keep cloud originals and source data on failed copy.
6. System-managed items: explicit review for simulator/runtime/Xcode components and eligible local Time Machine snapshots. Use supported management commands, fresh state and post-action verification; never infer success solely from exit status.
7. App and CLI leftovers: integrate existing uninstall behavior into Clean navigation without duplicate removal engines. Recheck ownership and running processes, preserve shared app data and distinguish package-manager removal from Trash.

Apple Intelligence removal through private macOS 27 APIs is excluded from the recommended first release because compatibility and recovery cannot be verified on the current environment. Automatic deletion schedules are deferred until the new shared engine is verified; manual Clean and existing CLI remain the first integration surfaces.

## UI

Keep the existing Clean entry point. Organize results by user purpose: caches, developer projects/worktrees, AI models, large files, apps/leftovers and system-managed storage. Each action explains what will change, whether recovery is possible, and why an item is retained. Use existing components where compatible with the user's UI rules: regular/bold, at most four font sizes, restrained colors, no pills/dividers/animations, explanatory microtext. No silent bulk-selection of review items.

## Verification and release gates

Tests use temporary fixtures and injected filesystem/process/command adapters, never live user cleanup. Cover ancestor symlink changes, leaf replacement, missing/unreadable paths, open files and process lookup failure, active Git operations, dirty/unpushed/ignored worktree data, model reference changes, duplicate mutation, copy failure, iCloud conflict, backup starting mid-batch, cancellation, partial results, privilege refusal and UI/CLI parity.

Run relevant Swift and Rust tests plus the complete supported suite, build the release, review the final diff independently, and test Clean in a development app against fixtures. Confirm the available toolchain rather than assuming xcode-select alone prevents Swift Package tests.

Increase marketing/build versions after checking the latest remote release. Package and sign the exact DMG, verify the Sparkle public key/signature/file length, upload the authorized release and publish the matching appcast. Verify the served feed and download. Never report released while either artifact or feed is missing.

Inventory old MacKit development app bundles, package outputs and disposable build directories before cleanup. Remove only identified obsolete MacKit development outputs, retain the verified release artifact and preserve source, signing keys, preferences, recordings and user data. Do not stop another session or remove its active build.

## Alternatives

- Safety-only patch: smaller release, but does not deliver the requested new Clean flows.
- Recommended full supported flow integration: broader work with feature-specific tests, excludes unverified private Apple APIs.
- Full Purge parity including private APIs and automation: highest scope and compatibility risk, requires additional OS-specific validation before release.

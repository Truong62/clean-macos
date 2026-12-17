# Clean upgrade verification

Scope: six Clean sections, shared UI/CLI Trash boundary, registered worktrees, default AI model stores, large-file actions, app leftovers and supported system storage.

## Executed checks

- Red/green fixtures reproduced replacement-after-scan, unsafe bulk selection, shared model references, file/cloud/system gates, false Trash success after staging-parent rename and explicit credential selection.
- Final supported CLT suite: **806 Swift Testing tests in 130 suites and 45 Rust tests passed**, exit 0, recorded in `/tmp/mackit-clean-final-2.log`.
- A combined screenshot/full-suite run hit the pre-existing media cancellation timing assertion (3.34 s versus a 3 s budget); cleanup tests passed. The normal suite is rerun separately from native screenshot capture to distinguish scheduling pressure from cleanup regressions.
- Native SwiftUI capture at 760 and 1120 pixels rendered the empty Clean entry view without starting a scan or removal. Screenshots were visually inspected.
- Independent reviews checked the shared engine, uninstall/CLI wiring, model/worktree checks, large-file copy verification and system command routing.
- Read-only host checks confirmed the APFS snapshot plist command and idle Time Machine state. Real installed-app metadata includes malformed/unverifiable bundles; this must retain uncertain leftovers without preventing removal of an independently verified selected app bundle.

## Safety cases covered

Identity replacement, ancestor symlinks, verified Apple path aliases, embedded NUL, unknown processes, sockets, credentials, Git locks/local/ignored/unpushed work, source mutation during copy, hardlinks, duplicate full hashes, destination collision, copied xattrs, APFS shared container, cloud upload/conflict/recheck/postcondition, snapshot UUID/newest/mounted/backup rules, runtime/Metal postconditions, partial failure and rollback without overwrite.

## Release artifact checks

Release build 1.0.70/build 71 completed using SwiftPM. `codesign --verify --deep --strict`, `hdiutil verify`, Sparkle EdDSA verification and embedded public-key matching passed. DMG length: 11,609,877 bytes. Signed CLI help and a read-only 4 KiB fixture scan passed; the fixture remained intact.

## Limits

Tests used temporary fixtures and injected Trash or system commands. No live user worktree/model/app was removed and no live snapshot, runtime, Metal component or iCloud download was deleted for testing. Native capture covers rendering, not automated mouse interactions through every permission dialog. The CLT target disables legacy XCTest; it does not replace a full-Xcode run or a real Sparkle in-place update.

Model discovery supports default stores. Unverifiable paths/state are retained. Worktree recovery is manual and requires both original tree and Git metadata paths. System-managed removal is permanent. Private Apple Intelligence APIs, new cleanup schedules and unverified privileged shell deletion are excluded.

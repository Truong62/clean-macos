#if canImport(XCTest)
import XCTest
import Darwin
@testable import CleanMacOS

final class CleanEngineTests: XCTestCase {
    func testRemovingDescendantsKeepsOnlySelectedAncestor() {
        let parent = artifact("/tmp/clean-engine/parent")
        let child = artifact("/tmp/clean-engine/parent/child")
        let sibling = artifact("/tmp/clean-engine/sibling")

        let filtered = AppViewModel.removingDescendants(from: [child, sibling, parent])

        XCTAssertEqual(Set(filtered.map(\.path)), Set([parent.path, sibling.path]))
    }

    func testPermissionFailureClassification() {
        let accessDenied = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        let operationNotPermitted = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let cocoaDenied = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        let missing = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))

        XCTAssertTrue(CleanerService.isRetryablePermissionError(accessDenied))
        XCTAssertTrue(CleanerService.isRetryablePermissionError(operationNotPermitted))
        XCTAssertTrue(CleanerService.isRetryablePermissionError(cocoaDenied))
        XCTAssertFalse(CleanerService.isRetryablePermissionError(missing))
    }

    func testProtectedPathsRemainUnsafeToDelete() {
        for path in ScannerService.protectedPaths {
            XCTAssertFalse(ScannerService.isSafeToDelete(path: path), path)
        }
        XCTAssertFalse(ScannerService.isSafeToDelete(path: FileManager.default.homeDirectoryForCurrentUser.path))
    }

    func testTrashFailureRetainsWholeDirectoryWithoutAdminRetry() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("clean-engine-retained-\(UUID().uuidString)")
        let child = root.appendingPathComponent("child.bin")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(count: 200_000).write(to: child)
        defer { try? fm.removeItem(at: root) }
        let cleaner = CleanerService(openPaths: { [] }, trash: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })
        let result = cleaner.reclaim([artifact(root.path)])
        let item = try XCTUnwrap(result.deleted.first)
        XCTAssertFalse(item.success)
        XCTAssertEqual(item.freedBytes, 0)
        XCTAssertEqual(result.totalMovedToTrash, 0)
        XCTAssertFalse(item.retryableAsAdmin)
        XCTAssertTrue(result.retryArtifacts.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: child.path))
    }

    private func artifact(_ path: String) -> Artifact {
        Artifact(
            path: path,
            name: (path as NSString).lastPathComponent,
            size: 1,
            category: .caches,
            description: "Test",
            needsSudo: false
        )
    }
}
#endif

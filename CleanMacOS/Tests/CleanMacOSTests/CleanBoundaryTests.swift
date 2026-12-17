import Foundation
import Testing
@testable import CleanMacOS

struct CleanBoundaryTests {
    @Test func replacedScanTargetIsRetained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("cache")
        try Data("original".utf8).write(to: path)
        let artifact = Artifact(path: path.path, name: "cache", size: 8, category: .caches, description: "", needsSudo: false)
        try FileManager.default.moveItem(at: path, to: root.appendingPathComponent("old"))
        try Data("replacement".utf8).write(to: path)
        let result = CleanerService().reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(FileManager.default.fileExists(atPath: path.path))
    }

    @Test func ancestorSymlinkCannotRedirectRemoval() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("keep".utf8).write(to: real.appendingPathComponent("cache"))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let target = link.appendingPathComponent("cache")
        let artifact = Artifact(path: target.path, name: "cache", size: 4, category: .caches, description: "", needsSudo: false)
        let result = CleanerService().reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(FileManager.default.fileExists(atPath: real.appendingPathComponent("cache").path))
    }

    @Test func privilegedCleanupRefusesShellFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("keep".utf8).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = Artifact(path: root.path, name: "cache", size: 4, category: .caches, description: "", needsSudo: true)
        let result = CleanerService().deletePrivileged([artifact])
        #expect(result.failCount == 1)
        #expect(result.deleted.first?.retryableAsAdmin == false)
        #expect(FileManager.default.fileExists(atPath: root.path))
    }
    @Test func successfulTrashDoesNotClaimFreedDiskSpace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cache")
        let retained = root.appendingPathComponent("trash-copy")
        try Data(repeating: 1, count: 8192).write(to: source)
        let artifact = Artifact(path: source.path, name: "cache", size: 8192, category: .caches, description: "", needsSudo: false)
        let cleaner = CleanerService(openPaths: { [] }, trash: { source in
            #expect(source.lastPathComponent == "cache")
            try FileManager.default.moveItem(at: source, to: retained)
        })
        let result = cleaner.reclaim([artifact])
        #expect(result.okCount == 1)
        #expect(result.totalFreed == 0)
        #expect(result.totalMovedToTrash > 0)
        #expect(FileManager.default.fileExists(atPath: retained.path))
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func unavailableProcessEvidenceRetainsData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("keep".utf8).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = Artifact(path: root.path, name: "cache", size: 4, category: .caches, description: "", needsSudo: false)
        let result = CleanerService(openPaths: { nil }, trash: { _ in Issue.record("Must not invoke Trash") }).reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(FileManager.default.fileExists(atPath: root.path))
    }

    @Test func trashFailureRestoresOriginalAndKeepsPartialBatchResult() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        for file in [first, second] { try Data(repeating: 1, count: 8192).write(to: file) }
        let artifacts = [first, second].map { Artifact(path: $0.path, name: $0.lastPathComponent, size: 8192, category: .caches, description: "", needsSudo: false) }
        let cleaner = CleanerService(openPaths: { [] }, trash: { source in
            if source.lastPathComponent.hasSuffix("second") { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }
            try FileManager.default.moveItem(at: source, to: root.appendingPathComponent("retained"))
        })
        let result = cleaner.reclaim(artifacts)
        #expect(result.okCount == 1 && result.failCount == 1)
        #expect(result.totalFreed == 0 && result.totalMovedToTrash > 0)
        #expect(FileManager.default.fileExists(atPath: second.path))
        #expect(result.retryArtifacts.isEmpty)
    }

    @Test func activeProjectAndGitLockAreRetained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let source = root.appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = Artifact(path: source.path, name: "node_modules", size: 0, category: .developer, description: "", needsSudo: false)
        let active = CleanerService(openPaths: { [CleanPolicy.normalized(root.path)] }, trash: { _ in Issue.record("Active project was moved") })
        #expect(active.reclaim([artifact]).failCount == 1)
        try Data().write(to: root.appendingPathComponent(".git/index.lock"))
        let locked = CleanerService(openPaths: { [] }, trash: { _ in Issue.record("Locked project was moved") })
        #expect(locked.reclaim([artifact]).failCount == 1)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func mutatedLeafAndSymlinkLeafAreRetained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cache")
        try Data("old".utf8).write(to: source)
        let artifact = Artifact(path: source.path, name: "cache", size: 3, category: .caches, description: "", needsSudo: false)
        let handle = try FileHandle(forWritingTo: source)
        try handle.write(contentsOf: Data("updated content".utf8))
        try handle.close()
        let cleaner = CleanerService(openPaths: { [] }, trash: { _ in Issue.record("Changed source was moved") })
        #expect(cleaner.reclaim([artifact]).failCount == 1)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        #expect(cleaner.moveToTrash([link.path]).failCount == 1)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func rollbackNeverOverwritesANewSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cache")
        try Data("original".utf8).write(to: source)
        let artifact = Artifact(path: source.path, name: "cache", size: 8, category: .caches, description: "", needsSudo: false)
        let cleaner = CleanerService(openPaths: { [] }, trash: { _ in
            try Data("new source".utf8).write(to: source)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })
        let result = cleaner.reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(try String(contentsOf: source, encoding: .utf8) == "new source")
        let staged = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".mackit-stage-") }
        #expect(try String(contentsOf: #require(staged).appendingPathComponent("cache"), encoding: .utf8) == "original")
        #expect(result.deleted.first?.error?.contains("Retained at") == true)
    }

    @Test func cancellationRetainsSelection() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("keep".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let artifact = Artifact(path: source.path, name: "cache", size: 4, category: .caches, description: "", needsSudo: false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return CleanerService(openPaths: { [] }, trash: { _ in Issue.record("Cancelled item moved") }).reclaim([artifact])
        }
        let result = await task.value
        #expect(result.failCount == 1)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func embeddedNullCannotSelectAPrefixPath() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("keep".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let artifact = Artifact(path: source.path + "\0ignored", name: "cache", size: 4, category: .caches, description: "", needsSudo: false)
        let result = CleanerService(openPaths: { [] }, trash: { _ in Issue.record("Invalid path moved") }).reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func renamedStagingParentCannotFalselyReportSuccess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cache")
        try Data("original".utf8).write(to: source)
        let artifact = Artifact(path: source.path, name: "cache", size: 8, category: .caches, description: "", needsSudo: false)
        let cleaner = CleanerService(openPaths: { [] }, trash: { staged in
            try FileManager.default.moveItem(at: staged.deletingLastPathComponent(), to: root.appendingPathComponent("renamed-stage"))
        })
        let result = cleaner.reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(result.okCount == 0 && result.totalMovedToTrash == 0)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func explicitPersonalSelectionStillRetainsCredentials() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("auth.json")
        try Data("private credential".utf8).write(to: source)
        let artifact = Artifact(path: source.path, name: "auth.json", size: 18, category: .personal, description: "", needsSudo: false,
                                isPersonalData: true, scanVerdict: CleanVerdict(tier: .review, reason: "Explicit selection"))
        let cleaner = CleanerService(openPaths: { [] }, trash: { staged in
            try FileManager.default.moveItem(at: staged, to: root.appendingPathComponent("unexpected-trash"))
        })
        let result = cleaner.reclaim([artifact])
        #expect(result.failCount == 1)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

}

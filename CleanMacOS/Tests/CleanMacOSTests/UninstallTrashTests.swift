import Foundation
import Testing
@testable import CleanMacOS

struct UninstallTrashTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uninstall-\(UUID().uuidString)")

    @Test func nonWritableAppBundleIsRetainedWithoutAdminFallback() throws {
        let app = folder.appendingPathComponent("Locked.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: app.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let result = CleanerService(openPaths: { [] }, trash: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }).moveToTrash([app.path])
        #expect(result.failCount == 1)
        #expect(result.deleted.first?.retryableAsAdmin == false)
    }

    @Test func trashDestinationAvoidsExistingNames() throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Slack.app"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fresh = CleanerService.trashDestination(for: "/Applications/Telegram.app", in: folder.path)
        let taken = CleanerService.trashDestination(for: "/Applications/Slack.app", in: folder.path)
        #expect(fresh == folder.appendingPathComponent("Telegram.app").path)
        #expect(taken != folder.appendingPathComponent("Slack.app").path)
        #expect(taken.hasPrefix(folder.appendingPathComponent("Slack ").path) && taken.hasSuffix(".app"))
    }

    @Test func privilegedTrashRefusesWithoutVerifiedHelper() {
        let item = Artifact(path: "/Applications/Example.app", name: "Example", size: 1, category: .personal, description: "", needsSudo: true)
        let result = CleanerService().moveToTrashPrivileged([item])
        #expect(result.failCount == 1)
        #expect(result.totalFreed == 0)
        #expect(result.deleted.first?.retryableAsAdmin == false)
    }
}

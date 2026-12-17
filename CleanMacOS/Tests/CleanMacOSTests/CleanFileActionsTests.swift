import Foundation
import Darwin
import Testing
@testable import CleanMacOS

struct CleanFileActionsTests {
    @Test func groupsEqualContentsButNotEqualSizesOrHardlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let other = root.appendingPathComponent("other")
        let link = root.appendingPathComponent("link")
        try Data("same".utf8).write(to: first)
        try Data("same".utf8).write(to: second)
        try Data("else".utf8).write(to: other)
        try FileManager.default.linkItem(at: first, to: link)
        let groups = try CleanFileActions.duplicateGroups(paths: [first.path, second.path, other.path, link.path])
        #expect(groups.count == 1)
        #expect(groups.first?.count == 2)
        #expect(groups.first?.contains(second.path) == true)
    }

    @Test func rejectsSymlinkAndChangedIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let link = root.appendingPathComponent("link")
        try Data("before".utf8).write(to: source)
        let identity = try CleanFileIdentity.capture(source)
        try Data("after!".utf8).write(to: source)
        #expect(throws: (any Error).self) { try identity.validate(source) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        #expect(throws: (any Error).self) { try CleanFileIdentity.capture(link) }
    }

    @Test func moveRefusesSameVolumeAndRetainsOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try Data("keep".utf8).write(to: source)
        let identity = try CleanFileIdentity.capture(source)
        #expect(throws: (any Error).self) {
            try CleanFileActions.moveVerified(source: source, destinationDirectory: root, expected: identity)
        }
        #expect(try Data(contentsOf: source) == Data("keep".utf8))
    }

    @Test func cloudGateRejectsEveryUnsafeState() {
        #expect(CleanCloudState(isCloud: true, uploaded: true, uploading: false, downloading: false, conflict: false, downloaded: true).canEvict)
        #expect(!CleanCloudState(isCloud: false, uploaded: true, uploading: false, downloading: false, conflict: false, downloaded: true).canEvict)
        #expect(!CleanCloudState(isCloud: true, uploaded: false, uploading: false, downloading: false, conflict: false, downloaded: true).canEvict)
        #expect(!CleanCloudState(isCloud: true, uploaded: true, uploading: true, downloading: false, conflict: false, downloaded: true).canEvict)
        #expect(!CleanCloudState(isCloud: true, uploaded: true, uploading: false, downloading: true, conflict: false, downloaded: true).canEvict)
        #expect(!CleanCloudState(isCloud: true, uploaded: true, uploading: false, downloading: false, conflict: true, downloaded: true).canEvict)
        #expect(!CleanCloudState(isCloud: true, uploaded: true, uploading: false, downloading: false, conflict: false, downloaded: false).canEvict)
    }
    @Test func verifiedMoveCopiesMetadataThenTrashesOnlyOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("destination")
        let trash = root.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try Data("original contents".utf8).write(to: source)
        let metadata = Data("metadata".utf8)
        #expect(metadata.withUnsafeBytes { setxattr(source.path, "com.mackit.fixture", $0.baseAddress, metadata.count, 0, 0) } == 0)
        let identity = try CleanFileIdentity.capture(source)
        var io = CleanFileMoveIO()
        io.checkDestination = { _, _ in }
        io.checkUnused = { _ in }
        io.trash = { artifact in try FileManager.default.moveItem(atPath: artifact.path, toPath: trash.path) }
        let target = try CleanFileActions.moveVerified(source: source, destinationDirectory: destination, expected: identity, io: io)
        #expect(try Data(contentsOf: target) == Data("original contents".utf8))
        #expect(try Data(contentsOf: trash) == Data(contentsOf: target))
        #expect(try CleanFileActions.extendedAttributes(target)["com.mackit.fixture"] == metadata)
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func corruptCopyAndSourceMutationNeverTrashOriginal() throws {
        for mutateSource in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let destination = root.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let source = root.appendingPathComponent("source")
            try Data("original".utf8).write(to: source)
            let identity = try CleanFileIdentity.capture(source)
            var io = CleanFileMoveIO()
            io.checkDestination = { _, _ in }
            io.checkUnused = { _ in }
            io.copy = { source, target in
                try FileManager.default.copyItem(at: source, to: target)
                try Data("changed!".utf8).write(to: mutateSource ? source : target)
            }
            var trashed = false
            io.trash = { _ in trashed = true }
            #expect(throws: (any Error).self) {
                try CleanFileActions.moveVerified(source: source, destinationDirectory: destination, expected: identity, io: io)
            }
            #expect(!trashed)
            #expect(FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test func destinationCollisionNeverOverwritesAndHardlinkedSourceIsRetained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = destination.appendingPathComponent("source")
        try Data("original".utf8).write(to: source)
        try Data("existing".utf8).write(to: target)
        var io = CleanFileMoveIO()
        io.checkDestination = { _, _ in }
        io.checkUnused = { _ in }
        io.trash = { _ in Issue.record("Must not trash") }
        #expect(throws: (any Error).self) {
            try CleanFileActions.moveVerified(source: source, destinationDirectory: destination, expected: CleanFileIdentity.capture(source), io: io)
        }
        #expect(try Data(contentsOf: target) == Data("existing".utf8))
        try FileManager.default.removeItem(at: target)
        try FileManager.default.linkItem(at: source, to: root.appendingPathComponent("alias"))
        #expect(throws: (any Error).self) {
            try CleanFileActions.moveVerified(source: source, destinationDirectory: destination, expected: CleanFileIdentity.capture(source), io: io)
        }
    }

    @Test func replacingSourceBeforeMoveIsRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try Data("original".utf8).write(to: source)
        let expected = try CleanFileIdentity.capture(source)
        try FileManager.default.removeItem(at: source)
        try Data("replacement".utf8).write(to: source)
        #expect(throws: (any Error).self) { try CleanFileActions.moveVerified(source: source, destinationDirectory: root, expected: expected) }
        #expect(try Data(contentsOf: source) == Data("replacement".utf8))
    }

    @Test func storageIndependenceRejectsSharedOrUnknownAPFSContainer() throws {
        let source: [String: Any] = ["FilesystemType": "apfs", "APFSContainerReference": "disk3"]
        #expect(throws: (any Error).self) { try CleanFileActions.validateStorageIndependence(source, source) }
        #expect(throws: (any Error).self) { try CleanFileActions.validateStorageIndependence(source, ["FilesystemType": "apfs"]) }
        #expect(throws: (any Error).self) { try CleanFileActions.validateStorageIndependence(source, [:]) }
        try CleanFileActions.validateStorageIndependence(source, ["FilesystemType": "apfs", "APFSContainerReference": "disk5"])
        try CleanFileActions.validateStorageIndependence(source, ["FilesystemType": "exfat"])
    }

    @Test func cloudRechecksStateAndRequiresConfirmedEviction() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try Data("cloud fixture".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: source.path)
        let identity = try CleanFileIdentity.capture(source)
        let ready = CleanCloudState(isCloud: true, uploaded: true, uploading: false, downloading: false, conflict: false, downloaded: true)
        let conflict = CleanCloudState(isCloud: true, uploaded: true, uploading: false, downloading: false, conflict: true, downloaded: true)
        var io = CleanCloudIO()
        var checks = 0
        var evicted = false
        io.state = { _ in checks += 1; return checks == 1 ? ready : conflict }
        io.checkUnused = { _ in }
        io.evict = { _ in evicted = true }
        io.isEvicted = { _ in true }
        #expect(throws: (any Error).self) { try CleanFileActions.evictLocalDownload(at: source, expected: identity, io: io) }
        #expect(!evicted)
        io.state = { _ in ready }
        io.isEvicted = { _ in false }
        #expect(throws: (any Error).self) { try CleanFileActions.evictLocalDownload(at: source, expected: identity, io: io) }
        #expect(evicted)
        io.isEvicted = { _ in true }
        try CleanFileActions.evictLocalDownload(at: source, expected: identity, io: io)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func cloudRetainsRecentlyEditedFileBeforeReadingAccountState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try Data("recent".utf8).write(to: source)
        var io = CleanCloudIO()
        io.state = { _ in Issue.record("Recent file must be blocked before iCloud read"); throw CleanFileActionError(message: "Unexpected") }
        #expect(throws: (any Error).self) { try CleanFileActions.evictLocalDownload(at: source, expected: CleanFileIdentity.capture(source), io: io) }
    }

}

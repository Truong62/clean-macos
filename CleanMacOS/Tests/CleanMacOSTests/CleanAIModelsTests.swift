import Foundation
import Testing
@testable import CleanMacOS

struct CleanAIModelsTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func manifest(_ root: URL, _ name: String, digests: [String]) throws {
        let path = root.appendingPathComponent(".ollama/models/manifests/registry.ollama.ai/library/\(name)/latest")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let object: [String: Any] = ["schemaVersion": 2, "config": ["digest": digests[0]], "layers": digests.dropFirst().map { ["digest": $0] }]
        try JSONSerialization.data(withJSONObject: object).write(to: path)
        for digest in digests {
            let blob = root.appendingPathComponent(".ollama/models/blobs/" + digest.replacingOccurrences(of: ":", with: "-"))
            try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: blob.path) { try Data(digest.utf8).write(to: blob) }
        }
    }

    private let a = "sha256:" + String(repeating: "a", count: 64)
    private let b = "sha256:" + String(repeating: "b", count: 64)

    @Test func discoversOllamaAsManualCandidatesAndNeverCredentials() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a, b])
        let models = CleanAIModels.scan(home: root.path)
        #expect(models.count == 1)
        #expect(models.first?.store == .ollama)
        #expect(models.first?.name.contains("alpha") == true)
        #expect(models.first?.artifact.requiresSelection == true)
    }

    @Test func newlySharedBlobsAreRetainedAtRemoval() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a, b])
        let candidate = try #require(CleanAIModels.scan(home: root.path).first)
        try manifest(root, "beta", digests: [b])
        var moved: [String] = []
        let result = CleanAIModels.remove(candidate, openPaths: { [] }, runningTools: { [] }) { artifact in
            moved.append(artifact.path)
            try? FileManager.default.removeItem(atPath: artifact.path)
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(result.success)
        #expect(moved.contains { $0.hasSuffix("sha256-" + String(repeating: "a", count: 64)) })
        #expect(!moved.contains { $0.hasSuffix("sha256-" + String(repeating: "b", count: 64)) })
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".ollama/models/blobs/sha256-" + String(repeating: "b", count: 64)).path))
    }

    @Test func sharedBytesAreExcludedFromReclaimEstimate() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a])
        try manifest(root, "beta", digests: [a])
        let candidates = CleanAIModels.scan(home: root.path)
        #expect(candidates.count == 2)
        for candidate in candidates { #expect(candidate.size == candidate.artifact.size) }
    }

    @Test func malformedOtherManifestAndRunningRuntimeBlockRemoval() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a])
        let candidate = try #require(CleanAIModels.scan(home: root.path).first)
        let malformed = root.appendingPathComponent(".ollama/models/manifests/broken")
        try Data("invalid".utf8).write(to: malformed)
        var attempts = 0
        let result = CleanAIModels.remove(candidate, openPaths: { [] }, runningTools: { [] }) { _ in
            attempts += 1
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!result.success)
        #expect(attempts == 0)
        try FileManager.default.removeItem(at: malformed)
        let busy = CleanAIModels.remove(candidate, openPaths: { [] }, runningTools: { ["ollama"] }) { _ in
            attempts += 1
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!busy.success)
        #expect(attempts == 0)
    }

    @Test func symlinkedStoreAndUnknownProcessStateAreRejected() throws {
        let root = try fixture()
        let other = try fixture()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: other) }
        try manifest(other, "alpha", digests: [a])
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(".ollama").path, withDestinationPath: other.appendingPathComponent(".ollama").path)
        #expect(CleanAIModels.scan(home: root.path).isEmpty)
        let candidate = try #require(CleanAIModels.scan(home: other.path).first)
        let result = CleanAIModels.remove(candidate, openPaths: { nil }, runningTools: { [] }) { _ in
            Issue.record("An unreadable activity snapshot must not delete data")
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!result.success)
    }

    @Test func referenceAddedAfterManifestRemovalStillProtectsBlob() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a])
        let candidate = try #require(CleanAIModels.scan(home: root.path).first)
        var moved: [String] = []
        let result = CleanAIModels.remove(candidate, openPaths: { [] }, runningTools: { [] }) { artifact in
            moved.append(artifact.path)
            try? FileManager.default.removeItem(atPath: artifact.path)
            if artifact.path == candidate.path { try? manifest(root, "beta", digests: [a]) }
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(result.success)
        #expect(moved == [candidate.path])
        #expect(result.keptPaths.count == 1)
    }

    @Test func changedSelectedManifestBlocksBeforeTrash() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a])
        let candidate = try #require(CleanAIModels.scan(home: root.path).first)
        try manifest(root, "alpha", digests: [b])
        let result = CleanAIModels.remove(candidate, openPaths: { [] }, runningTools: { [] }) { _ in
            Issue.record("Changed manifest must not be removed")
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!result.success)
    }

    @Test func successfulCallbackWithoutActualMoveIsNotSuccess() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try manifest(root, "alpha", digests: [a])
        let candidate = try #require(CleanAIModels.scan(home: root.path).first)
        let result = CleanAIModels.remove(candidate, openPaths: { [] }, runningTools: { [] }) { _ in
            CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!result.success)
        #expect(result.removedPaths.isEmpty)
    }

    @Test func knownHuggingFaceAndLMStudioFoldersExcludeAccountFiles() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let hub = root.appendingPathComponent(".cache/huggingface/hub/models--fixture")
        try FileManager.default.createDirectory(at: hub.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hub.appendingPathComponent("snapshots"), withIntermediateDirectories: true)
        try Data("account secret".utf8).write(to: root.appendingPathComponent(".cache/huggingface/token"))
        let studio = root.appendingPathComponent(".lmstudio/models/fixture/model")
        try FileManager.default.createDirectory(at: studio, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: studio.appendingPathComponent("model.gguf"))
        let candidates = CleanAIModels.scan(home: root.path)
        #expect(Set(candidates.map(\.store)) == [.huggingFace, .lmStudio])
        #expect(!candidates.contains { $0.path.hasSuffix("token") })
        let huggingFace = try #require(candidates.first { $0.store == .huggingFace })
        let busy = CleanAIModels.remove(huggingFace, openPaths: { [] }, runningTools: { ["python3"] }) { _ in
            Issue.record("Running model tool must protect the store")
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!busy.success)
        let studioCandidate = try #require(candidates.first { $0.store == .lmStudio })
        let result = CleanAIModels.remove(studioCandidate, openPaths: { [] }, runningTools: { [] }) { artifact in
            try? FileManager.default.moveItem(atPath: artifact.path, toPath: root.appendingPathComponent("trashed-model").path)
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(result.success)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".cache/huggingface/token").path))
    }
}

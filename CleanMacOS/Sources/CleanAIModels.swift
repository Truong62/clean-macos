import Foundation

enum CleanAIModelStore: String, Sendable {
    case ollama = "Ollama"
    case huggingFace = "Hugging Face"
    case lmStudio = "LM Studio"
}

struct CleanAIModelCandidate: Identifiable, Sendable {
    let artifact: Artifact
    let store: CleanAIModelStore
    let root: String
    let blobs: [Artifact]
    let manifest: Data?
    let blockedReason: String?
    let exclusiveBlobBytes: Int64
    var id: String { artifact.path }
    var path: String { artifact.path }
    var name: String { artifact.name }
    var size: Int64 { artifact.size + exclusiveBlobBytes }
}

enum CleanAIModels {
    private struct Manifest {
        let data: Data
        let digests: Set<String>
    }

    private enum StoreError: Error {
        case unreadable
    }

    static func scan(home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [CleanAIModelCandidate] {
        guard CleanManagedPaths.isPlain(home) else { return [] }
        let home = CleanerService.canonicalSystemPath(home)
        var candidates: [CleanAIModelCandidate] = []
        let ollama = home + "/.ollama/models"
        if CleanManagedPaths.isPlain(ollama), let graph = try? manifests(in: ollama) {
            for (path, manifest) in graph where !Task.isCancelled {
                let blobs = manifest.digests.sorted().compactMap { digest -> Artifact? in
                    let blob = blobPath(digest, root: ollama)
                    guard CleanManagedPaths.isPlain(blob) else { return nil }
                    return fileArtifact(blob, name: URL(fileURLWithPath: blob).lastPathComponent, detail: "Model content; shared blobs are kept")
                }
                let name = path.replacingOccurrences(of: ollama + "/manifests/", with: "")
                let exclusiveBytes = blobs.filter { blob in
                    !graph.contains { other, value in other != path && value.digests.contains { blobPath($0, root: ollama) == blob.path } }
                }.reduce(Int64(0)) { $0 + $1.size }
                candidates.append(CleanAIModelCandidate(
                    artifact: fileArtifact(path, name: name, detail: "Manual review. Removes this model; content shared by other Ollama models is kept."),
                    store: .ollama, root: ollama, blobs: blobs, manifest: manifest.data,
                    blockedReason: blobs.count == manifest.digests.count ? nil : "Some model files are missing, unreadable or symbolic links",
                    exclusiveBlobBytes: exclusiveBytes))
            }
        }
        let hub = home + "/.cache/huggingface/hub"
        if CleanManagedPaths.isPlain(hub), let names = try? FileManager.default.contentsOfDirectory(atPath: hub) {
            for name in names where name.hasPrefix("models--") {
                let path = hub + "/" + name
                guard CleanManagedPaths.isPlain(path), FileManager.default.fileExists(atPath: path + "/blobs"),
                      FileManager.default.fileExists(atPath: path + "/snapshots") else { continue }
                candidates.append(CleanAIModelCandidate(
                    artifact: CleanManagedPaths.artifact(path, name: name.replacingOccurrences(of: "models--", with: ""), detail: "Manual review. Model downloads are moved to Trash; account settings are kept."),
                    store: .huggingFace, root: hub, blobs: [], manifest: nil, blockedReason: nil, exclusiveBlobBytes: 0))
            }
        }
        for root in [home + "/.lmstudio/models", home + "/.cache/lm-studio/models"] where CleanManagedPaths.isPlain(root) {
            let publishers = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            for publisher in publishers {
                let publisherPath = root + "/" + publisher
                guard CleanManagedPaths.isPlain(publisherPath),
                      let models = try? FileManager.default.contentsOfDirectory(atPath: publisherPath) else { continue }
                for model in models {
                    let path = publisherPath + "/" + model
                    guard CleanManagedPaths.isPlain(path), let files = try? FileManager.default.contentsOfDirectory(atPath: path),
                          files.contains(where: { $0.lowercased().hasSuffix(".gguf") }) else { continue }
                    candidates.append(CleanAIModelCandidate(
                        artifact: CleanManagedPaths.artifact(path, name: publisher + "/" + model, detail: "Manual review. Moves all model files in this folder to Trash."),
                        store: .lmStudio, root: root, blobs: [], manifest: nil, blockedReason: nil, exclusiveBlobBytes: 0))
                }
            }
        }
        return candidates.sorted { $0.size > $1.size }
    }

    static func remove(_ candidate: CleanAIModelCandidate, openPaths: () -> Set<String>? = OpenFiles.paths,
                       runningTools: () -> Set<String>? = runningModelTools,
                       trash: (Artifact) -> CleanResult = CleanManagedPaths.trash) -> CleanManagedRemovalResult {
        var outcome = CleanManagedRemovalResult()
        func activityError() -> String? {
            if Task.isCancelled { return "Removal was cancelled; remaining model files were kept" }
            guard let paths = openPaths(), let tools = runningTools() else { return "Model activity could not be verified" }
            let names: [String]
            switch candidate.store {
            case .ollama: names = ["ollama"]
            case .huggingFace: names = ["python", "huggingface", "transformers", "mlx", "vllm"]
            case .lmStudio: names = ["lm studio", "lm-studio", "lmstudio", "lms", "llama"]
            }
            guard !tools.contains(where: { tool in names.contains { tool.lowercased().contains($0) } }),
                  !CleanManagedPaths.busy(candidate.root, paths: paths) else {
                return "A model runtime or process is using this store. Quit it before removing models."
            }
            return nil
        }
        if let error = candidate.blockedReason ?? activityError() {
            outcome.errors.append(error)
            return outcome
        }
        guard CleanManagedPaths.isPlain(candidate.root), CleanManagedPaths.isPlain(candidate.path),
              candidate.path.hasPrefix(candidate.root + "/") else {
            outcome.errors.append("Model path ownership or symbolic links changed. Scan again.")
            return outcome
        }
        if candidate.store != .ollama {
            _ = CleanManagedPaths.record(candidate.artifact, result: trash(candidate.artifact), into: &outcome)
            return outcome
        }
        guard let graph = try? manifests(in: candidate.root), let original = graph[candidate.path],
              original.data == candidate.manifest else {
            outcome.errors.append("Model manifests changed or could not be verified. Scan again.")
            return outcome
        }
        guard CleanManagedPaths.record(candidate.artifact, result: trash(candidate.artifact), into: &outcome) else { return outcome }
        for blob in candidate.blobs {
            if let error = activityError() {
                outcome.errors.append(error)
                outcome.keptPaths.append(blob.path)
                continue
            }
            guard let fresh = try? manifests(in: candidate.root) else {
                outcome.errors.append("The model manifest graph changed or became unreadable. Remaining blobs were kept.")
                outcome.keptPaths.append(blob.path)
                continue
            }
            let referenced = fresh.values.contains { manifest in
                manifest.digests.contains { blobPath($0, root: candidate.root) == blob.path }
            }
            if referenced {
                outcome.keptPaths.append(blob.path)
                continue
            }
            guard CleanManagedPaths.isPlain(blob.path), blob.path.hasPrefix(candidate.root + "/blobs/") else {
                outcome.errors.append("A model blob changed ownership or became a symbolic link")
                outcome.keptPaths.append(blob.path)
                continue
            }
            _ = CleanManagedPaths.record(blob, result: trash(blob), into: &outcome)
        }
        return outcome
    }

    static func runningModelTools() -> Set<String>? {
        let result = CommandRunner.run("/bin/ps", ["-axo", "comm="])
        guard result.status == 0, !result.output.isEmpty else { return nil }
        return Set(result.output.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) })
    }

    private static func fileArtifact(_ path: String, name: String, detail: String) -> Artifact {
        var artifact = Artifact(path: path, name: name, size: ScannerService.physicalSize(path: path), category: .developer,
                                description: detail, needsSudo: false)
        artifact.requiresSelection = true
        artifact.scanVerdict = CleanVerdict(tier: .manual, reason: detail)
        return artifact
    }

    private static func blobPath(_ digest: String, root: String) -> String {
        root + "/blobs/" + digest.replacingOccurrences(of: ":", with: "-")
    }

    private static func manifests(in root: String) throws -> [String: Manifest] {
        let directory = root + "/manifests"
        guard CleanManagedPaths.isPlain(directory) else { throw StoreError.unreadable }
        var result: [String: Manifest] = [:]
        var count = 0
        func visit(_ path: String, depth: Int) throws {
            count += 1
            guard depth <= 10, count <= 20_000, CleanManagedPaths.isPlain(path) else { throw StoreError.unreadable }
            guard !Task.isCancelled else { throw StoreError.unreadable }
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
            if values.isDirectory == true {
                for name in try FileManager.default.contentsOfDirectory(atPath: path) {
                    try visit(path + "/" + name, depth: depth + 1)
                }
                return
            }
            guard values.isRegularFile == true, let size = values.fileSize, size <= 4_194_304 else { throw StoreError.unreadable }
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 4_194_305) ?? Data()
            guard data.count <= 4_194_304,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["schemaVersion"] as? Int == 2,
                  let config = object["config"] as? [String: Any],
                  let layers = object["layers"] as? [[String: Any]] else { throw StoreError.unreadable }
            var digests = Set<String>()
            for entry in [config] + layers {
                guard let digest = entry["digest"] as? String, digest.hasPrefix("sha256:"), digest.count == 71,
                      digest.dropFirst(7).allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains(String($0))) }) else {
                    throw StoreError.unreadable
                }
                digests.insert(digest)
            }
            result[path] = Manifest(data: data, digests: digests)
        }
        try visit(directory, depth: 0)
        return result
    }
}

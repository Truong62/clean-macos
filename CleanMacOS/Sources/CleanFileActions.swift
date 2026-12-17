import Foundation
import CryptoKit
import Darwin

struct CleanFileActionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct CleanFileIdentity: Hashable, Sendable, Encodable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64

    static func capture(_ url: URL) throws -> Self {
        try validateAncestors(url)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CleanFileActionError(message: "Only readable regular files are supported.")
        }
        return Self(info)
    }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }

    static func validateAncestors(_ url: URL) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else {
            throw CleanFileActionError(message: "A local absolute path is required.")
        }
        var current = url.standardizedFileURL
        while current.path != "/" {
            var info = stat()
            guard lstat(current.path, &info) == 0 else {
                throw CleanFileActionError(message: "The path cannot be read: \(current.path)")
            }
            if info.st_mode & S_IFMT == S_IFLNK {
                let allowed = ["/var": "/private/var", "/tmp": "/private/tmp", "/etc": "/private/etc"]
                let link = try FileManager.default.destinationOfSymbolicLink(atPath: current.path)
                let destination = link.hasPrefix("/") ? link : "/" + link
                guard allowed[current.path] == destination else {
                    throw CleanFileActionError(message: "Symbolic links are not supported.")
                }
            }
            current.deleteLastPathComponent()
        }
    }

    func validate(_ url: URL) throws {
        guard try Self.capture(url) == self else { throw CleanFileActionError(message: "The file changed. Scan again.") }
    }
}

struct CleanCloudState: Sendable {
    let isCloud: Bool
    let uploaded: Bool
    let uploading: Bool
    let downloading: Bool
    let conflict: Bool
    let downloaded: Bool
    var canEvict: Bool { isCloud && uploaded && !uploading && !downloading && !conflict && downloaded }
}

struct CleanFileMoveIO {
    var checkDestination: (URL, URL) throws -> Void = { try CleanFileActions.checkDestination($0, $1) }
    var checkUnused: (URL) throws -> Void = { try CleanFileActions.ensureUnused($0, runner: CleanStorageCommandRunner(timeout: 15)) }
    var copy: (URL, URL) throws -> Void = { source, target in
        guard copyfile(source.path, target.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL)) == 0 else {
            throw CleanFileActionError(message: "Copy failed. The original was kept; inspect the partial copy at \(target.path).")
        }
    }
    var trash: (Artifact) throws -> Void = { artifact in
        let result = CleanerService().moveToTrash([artifact])
        guard result.okCount == 1, result.failCount == 0 else {
            throw CleanFileActionError(message: "The verified copy is available, but the source could not be moved to Trash.")
        }
    }
}

enum CleanFileActions {
    static func duplicateGroups(paths: [String]) throws -> [[String]] {
        var sizes: [Int64: [(String, CleanFileIdentity)]] = [:]
        var seen = Set<String>()
        for path in paths {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: path)
            guard let identity = try? CleanFileIdentity.capture(url), identity.size > 0 else { continue }
            guard seen.insert("\(identity.device):\(identity.inode)").inserted else { continue }
            sizes[identity.size, default: []].append((path, identity))
        }
        var groups: [[String]] = []
        for candidates in sizes.values where candidates.count > 1 {
            var hashes: [String: [(String, CleanFileIdentity)]] = [:]
            for (path, identity) in candidates {
                let hash = try digest(URL(fileURLWithPath: path), expected: identity)
                hashes[hash, default: []].append((path, identity))
            }
            for matches in hashes.values where matches.count > 1 {
                for (path, identity) in matches { try identity.validate(URL(fileURLWithPath: path)) }
                groups.append(matches.map(\.0).sorted())
            }
        }
        return groups.sorted { $0[0] < $1[0] }
    }

    static func digest(_ url: URL, expected: CleanFileIdentity) throws -> String {
        try expected.validate(url)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CleanFileActionError(message: "Cannot open file for verification.") }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, CleanFileIdentity(before) == expected else {
            throw CleanFileActionError(message: "The file changed before verification.")
        }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            try Task.checkCancellation()
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else { throw CleanFileActionError(message: "Failed to read the complete file.") }
            hash.update(data: Data(buffer.prefix(count)))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, CleanFileIdentity(after) == expected else {
            throw CleanFileActionError(message: "The file changed while being verified.")
        }
        try expected.validate(url)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func ensureUnused(_ url: URL, runner: any CommandRunning = CleanStorageCommandRunner(timeout: 15)) throws {
        let result = runner.run("/usr/sbin/lsof", ["-nP", "-t", "--", url.path])
        guard result.status == 1, result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              result.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CleanFileActionError(message: "The file is open, or its usage could not be verified.")
        }
    }

    static func checkDestination(_ source: URL, _ destination: URL, runner: any CommandRunning = CleanStorageCommandRunner(timeout: 15)) throws {
        try CleanFileIdentity.validateAncestors(destination)
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .isDirectoryKey, .volumeURLKey]
        let from = try source.resourceValues(forKeys: keys)
        let to = try destination.resourceValues(forKeys: keys)
        guard to.isDirectory == true, from.volumeIsLocal == true, to.volumeIsLocal == true,
              to.volumeIsReadOnly == false, let sourceVolume = from.volumeIdentifier as? NSObject,
              let targetVolume = to.volumeIdentifier as? NSObject, !sourceVolume.isEqual(targetVolume),
              let sourceRoot = from.volume, let targetRoot = to.volume else {
            throw CleanFileActionError(message: "Choose a writable folder on a different local volume.")
        }
        var volumes: [[String: Any]] = []
        for volume in [sourceRoot, targetRoot] {
            let result = runner.run("/usr/sbin/diskutil", ["info", "-plist", volume.path])
            guard result.status == 0,
                  let info = try PropertyListSerialization.propertyList(from: Data(result.output.utf8), format: nil) as? [String: Any] else {
                throw CleanFileActionError(message: "Cannot verify destination storage independence.")
            }
            volumes.append(info)
        }
        try validateStorageIndependence(volumes[0], volumes[1])
    }

    static func validateStorageIndependence(_ source: [String: Any], _ destination: [String: Any]) throws {
        var containers: [String?] = []
        for info in [source, destination] {
            guard let filesystem = info["FilesystemType"] as? String, !filesystem.isEmpty else {
                throw CleanFileActionError(message: "Cannot verify the filesystem type.")
            }
            let container = info["APFSContainerReference"] as? String
            if filesystem.lowercased() == "apfs", container?.isEmpty != false {
                throw CleanFileActionError(message: "Cannot verify APFS container identity.")
            }
            containers.append(container)
        }
        guard containers[0] == nil || containers[0] != containers[1] else {
            throw CleanFileActionError(message: "Choose a volume outside the source APFS container.")
        }
    }

    static func moveVerified(source: URL, destinationDirectory: URL, expected: CleanFileIdentity,
                             io: CleanFileMoveIO = CleanFileMoveIO()) throws -> URL {
        try Task.checkCancellation()
        try expected.validate(source)
        let artifact = Artifact(path: source.path, name: source.lastPathComponent, size: expected.size,
                                category: .personal, description: "Verified cross-volume copy", needsSudo: false, isPersonalData: true)
        try expected.validate(source)
        var info = stat()
        guard lstat(source.path, &info) == 0, info.st_nlink == 1,
              info.st_flags & ~UInt32(UF_HIDDEN) == 0 else {
            throw CleanFileActionError(message: "Hard-linked, compressed, immutable or append-only files are retained.")
        }
        try io.checkDestination(source, destinationDirectory)
        guard let directoryIdentity = CleanSourceIdentity.capture(destinationDirectory.path) else {
            throw CleanFileActionError(message: "Cannot verify the destination folder.")
        }
        try io.checkUnused(source)
        let metadata = try extendedAttributes(source)
        let originalHash = try digest(source, expected: expected)
        let target = destinationDirectory.appendingPathComponent(source.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw CleanFileActionError(message: "The destination already exists. Nothing was overwritten.")
        }
        let staging = destinationDirectory.appendingPathComponent(".mackit-copy-" + UUID().uuidString)
        try io.copy(source, staging)
        let stagingIdentity = try CleanFileIdentity.capture(staging)
        let handle = try FileHandle(forWritingTo: staging)
        try handle.synchronize()
        try handle.close()
        guard try digest(staging, expected: stagingIdentity) == originalHash,
              try digest(source, expected: expected) == originalHash,
              try extendedAttributes(staging) == metadata,
              try extendedAttributes(source) == metadata else {
            throw CleanFileActionError(message: "Copy verification failed. The original was kept; inspect \(staging.path).")
        }
        try CleanFileIdentity.validateAncestors(destinationDirectory)
        guard let currentDirectory = CleanSourceIdentity.capture(destinationDirectory.path),
              directoryIdentity.device == currentDirectory.device, directoryIdentity.inode == currentDirectory.inode else {
            throw CleanFileActionError(message: "The destination folder changed. The original was kept.")
        }
        try stagingIdentity.validate(staging)
        guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CleanFileActionError(message: "The destination changed. The original and verified staged copy were kept.")
        }
        let targetIdentity = try CleanFileIdentity.capture(target)
        let directoryFD = open(destinationDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw CleanFileActionError(message: "Cannot synchronize the destination. The original was kept.") }
        let synced = fsync(directoryFD)
        close(directoryFD)
        guard synced == 0 else { throw CleanFileActionError(message: "Cannot synchronize the destination. The original was kept.") }
        try Task.checkCancellation()
        try io.checkUnused(source)
        try expected.validate(source)
        try targetIdentity.validate(target)
        guard try digest(target, expected: targetIdentity) == originalHash,
              try extendedAttributes(target) == metadata else {
            throw CleanFileActionError(message: "The destination changed after copy. The original was kept.")
        }
        try io.trash(artifact)
        return target
    }

    static func extendedAttributes(_ url: URL) throws -> [String: Data] {
        let length = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard length >= 0 else { throw CleanFileActionError(message: "Cannot verify file metadata.") }
        if length == 0 { return [:] }
        var names = [CChar](repeating: 0, count: length)
        guard listxattr(url.path, &names, length, XATTR_NOFOLLOW) == length else {
            throw CleanFileActionError(message: "File metadata changed during verification.")
        }
        var result: [String: Data] = [:]
        for raw in names.split(separator: 0) {
            let name = String(decoding: raw.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { throw CleanFileActionError(message: "Cannot read extended file metadata.") }
            var data = Data(count: size)
            let readSize = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
            guard readSize == size else { throw CleanFileActionError(message: "Extended file metadata changed.") }
            result[name] = data
        }
        return result
    }

    static func cloudState(_ url: URL) throws -> CleanCloudState {
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemDownloadingStatusKey])
        guard let uploading = values.ubiquitousItemIsUploading, let downloading = values.ubiquitousItemIsDownloading,
              let conflict = values.ubiquitousItemHasUnresolvedConflicts else {
            throw CleanFileActionError(message: "iCloud synchronization status is unavailable.")
        }
        return CleanCloudState(isCloud: values.isUbiquitousItem == true,
            uploaded: values.ubiquitousItemIsUploaded == true, uploading: uploading,
            downloading: downloading, conflict: conflict,
            downloaded: values.ubiquitousItemDownloadingStatus == .current)
    }

    static func evictLocalDownload(at url: URL, expected: CleanFileIdentity, io: CleanCloudIO = CleanCloudIO(), now: Date = Date()) throws {
        try Task.checkCancellation()
        try expected.validate(url)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_nlink == 1, info.st_flags & ~UInt32(UF_HIDDEN) == 0,
              now.timeIntervalSince1970 - Double(expected.modifiedSeconds) >= 300 else {
            throw CleanFileActionError(message: "Keep recently edited, hard-linked or protected files downloaded. Wait five minutes after editing.")
        }
        guard try io.state(url).canEvict else {
            throw CleanFileActionError(message: "Only fully uploaded, current iCloud files without conflicts can be evicted.")
        }
        try io.checkUnused(url)
        try expected.validate(url)
        guard try io.state(url).canEvict else {
            throw CleanFileActionError(message: "iCloud state changed. The local file was kept.")
        }
        try io.evict(url)
        guard try io.isEvicted(url) else {
            throw CleanFileActionError(message: "iCloud accepted the request, but eviction is not yet confirmed. Refresh before retrying.")
        }
    }
}

struct CleanCloudIO {
    var state: (URL) throws -> CleanCloudState = CleanFileActions.cloudState
    var checkUnused: (URL) throws -> Void = { try CleanFileActions.ensureUnused($0) }
    var evict: (URL) throws -> Void = { try FileManager.default.evictUbiquitousItem(at: $0) }
    var isEvicted: (URL) throws -> Bool = { url in
        let state = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        return state.isUbiquitousItem == true && state.ubiquitousItemDownloadingStatus == .notDownloaded
    }
}

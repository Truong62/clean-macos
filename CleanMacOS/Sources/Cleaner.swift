import Foundation
import AppKit
import Darwin

struct CleanSourceIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let owner: uid_t
    let mode: mode_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    static func capture(_ path: String) -> Self? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Self(info)
    }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        owner = info.st_uid
        mode = info.st_mode
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }

    func sameObject(as other: Self) -> Bool {
        device == other.device && inode == other.inode && owner == other.owner && mode == other.mode
            && size == other.size && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

final class CleanerService: Sendable {
    private let openPaths: @Sendable () -> Set<String>?
    private let trash: @Sendable (URL) throws -> Void

    init(openPaths: @escaping @Sendable () -> Set<String>? = { OpenFiles.paths() },
         trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.openPaths = openPaths
        self.trash = trash
    }

    func reclaim(_ artifacts: [Artifact], progress: CLIProgress? = nil) -> CleanResult {
        var results: [DeleteResult] = []
        for artifact in artifacts.flatMap(\.targets) {
            defer { progress?.advance() }
            if Task<Never, Never>.isCancelled {
                results.append(failure(artifact, "Cleanup cancelled; item retained"))
            } else if artifact.reclaim.isCommand {
                results.append(failure(artifact, "Use the dedicated management action so its result can be verified"))
            } else {
                results.append(trashArtifact(artifact))
            }
        }
        return result(results)
    }

    func moveToTrash(_ artifacts: [Artifact], progress: CLIProgress? = nil) -> CleanResult {
        reclaim(artifacts, progress: progress)
    }

    func moveToTrash(_ paths: [String], progress: CLIProgress? = nil) -> CleanResult {
        moveToTrash(paths.map {
            Artifact(path: $0, name: ($0 as NSString).lastPathComponent, size: 0, category: .personal,
                     description: "Explicit selection", needsSudo: false, isPersonalData: true)
        }, progress: progress)
    }

    func moveToTrashPrivileged(_ artifacts: [Artifact]) -> CleanResult {
        deletePrivileged(artifacts)
    }

    func deletePrivileged(_ artifacts: [Artifact]) -> CleanResult {
        result(artifacts.flatMap(\.targets).map {
            failure($0, "Administrator cleanup is unavailable without a verified privileged helper. Item retained.")
        })
    }

    static func trashDestination(for path: String, in trashDir: String) -> String {
        let name = (path as NSString).lastPathComponent
        let candidate = (trashDir as NSString).appendingPathComponent(name)
        guard CleanSourceIdentity.capture(candidate) != nil else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        let stamp = UUID().uuidString.prefix(8)
        return (trashDir as NSString).appendingPathComponent(ext.isEmpty ? "\(base) \(stamp)" : "\(base) \(stamp).\(ext)")
    }

    static func shellQuote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func isRetryablePermissionError(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(error.code) { return true }
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteNoPermissionError { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isRetryablePermissionError) ?? false
    }

    private func trashArtifact(_ artifact: Artifact) -> DeleteResult {
        guard artifact.path.hasPrefix("/"), !artifact.path.contains("\0") else {
            return failure(artifact, "A valid absolute path is required")
        }
        guard artifact.versionLink == nil else {
            return failure(artifact, "This version has a managed link. Remove it with its package manager.")
        }
        guard let expected = artifact.sourceIdentity else { return failure(artifact, "No scan identity. Scan again.") }
        let path = Self.canonicalSystemPath(artifact.path)
        guard path.hasPrefix("/"), ScannerService.isSafeToDelete(path: path), Self.componentsAreSafe(path),
              !Self.protectedLocation(path) else {
            return failure(artifact, "Protected path or symbolic link. Item retained.")
        }
        guard expected.owner == getuid(), expected.mode & S_IFMT == S_IFREG || expected.mode & S_IFMT == S_IFDIR else {
            return failure(artifact, "Ownership or file type cannot be safely verified")
        }
        guard CleanSourceIdentity.capture(path) == expected else { return failure(artifact, "The item changed since the scan. Scan again.") }
        guard let open = openPaths() else { return failure(artifact, "Could not verify running processes. Item retained.") }
        if open.contains(CleanPolicy.normalized(path)) || open.contains(path) {
            return failure(artifact, "In use by a running process")
        }
        if let reason = Self.projectRefusal(path, open: open) { return failure(artifact, reason) }
        let measured = FolderInspector.measure(path)
        guard !measured.facts.isUnreadable, !measured.facts.hasSocket, measured.facts.isOwnedByUser else {
            return failure(artifact, "The item is unreadable, contains an active socket or belongs to another user")
        }
        guard !measured.facts.hasSignInData else {
            return failure(artifact, "Contains sign-in credentials. MacKit keeps account data for every cleanup mode.")
        }
        if artifact.scanVerdict?.tier == .safe, measured.facts.hasGitClone {
            return failure(artifact, "New project data found. Review this item again.")
        }
        if artifact.scanVerdict?.tier == .safe {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let apps = NSWorkspace.shared.runningApplications.flatMap {
                CleanPolicy.names(ofAppWith: $0.bundleIdentifier, title: $0.localizedName)
            }
            let context = CleanContext(home: home, userTemp: CleanInventory.darwinFolder(_CS_DARWIN_USER_TEMP_DIR),
                                       userCache: CleanInventory.darwinFolder(_CS_DARWIN_USER_CACHE_DIR),
                                       runningApps: Set(apps), now: .now, project: GitProject.state(of:))
            let verdict = CleanPolicy.verdict(for: artifact, facts: measured.facts, in: context)
            guard verdict.tier == .safe else { return failure(artifact, "Safety changed: " + verdict.reason) }
        }
        guard CleanSourceIdentity.capture(path) == expected, Self.componentsAreSafe(path) else {
            return failure(artifact, "The item changed while it was being checked. Scan again.")
        }
        guard let latestOpen = openPaths() else { return failure(artifact, "Process verification failed before cleanup") }
        guard !latestOpen.contains(path), !latestOpen.contains(CleanPolicy.normalized(path)) else {
            return failure(artifact, "The item became active before cleanup")
        }
        if let reason = Self.projectRefusal(path, open: latestOpen) { return failure(artifact, reason) }
        guard !Task<Never, Never>.isCancelled else { return failure(artifact, "Cleanup cancelled; item retained") }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let descriptor = Self.openDirectory(parent)
        guard descriptor >= 0 else { return failure(artifact, "Could not safely open the containing folder") }
        defer { close(descriptor) }
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0, CleanSourceIdentity(info) == expected else {
            return failure(artifact, "The source changed immediately before cleanup")
        }
        let stagingName = ".mackit-stage-\(UUID().uuidString)"
        guard mkdirat(descriptor, stagingName, 0o700) == 0 else {
            return failure(artifact, "Could not create a private staging folder")
        }
        let stagingDescriptor = openat(descriptor, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stagingDescriptor >= 0 else {
            unlinkat(descriptor, stagingName, AT_REMOVEDIR)
            return failure(artifact, "Could not open the private staging folder")
        }
        defer {
            close(stagingDescriptor)
            unlinkat(descriptor, stagingName, AT_REMOVEDIR)
        }
        guard renameatx_np(descriptor, name, stagingDescriptor, name, UInt32(RENAME_EXCL)) == 0 else {
            return failure(artifact, "Could not stage item safely: \(String(cString: strerror(errno)))")
        }
        let staged = URL(fileURLWithPath: parent).appendingPathComponent(stagingName).appendingPathComponent(name)
        func restore(_ message: String) -> DeleteResult {
            let restored = renameatx_np(stagingDescriptor, name, descriptor, name, UInt32(RENAME_EXCL)) == 0
            return failure(artifact, restored ? message : "\(message). Retained at \(staged.path); original name is occupied or inaccessible.")
        }
        guard fstatat(stagingDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              expected.sameObject(as: CleanSourceIdentity(info)), Self.componentsAreSafe(staged.path),
              CleanSourceIdentity.capture(staged.path).map({ expected.sameObject(as: $0) }) == true else {
            return restore("The staged item changed. Nothing was deleted")
        }
        do {
            try trash(staged)
            guard fstatat(stagingDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
                return restore("Trash did not move the item or its removal could not be verified")
            }
            return DeleteResult(path: artifact.path, name: artifact.name, size: measured.size, freedBytes: 0,
                                movedToTrashBytes: measured.size, wasMovedToTrash: true, success: true, error: nil)
        } catch {
            return restore(error.localizedDescription)
        }
    }

    static func canonicalSystemPath(_ path: String) -> String {
        let path = (path as NSString).standardizingPath
        for alias in ["/var", "/tmp", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            return "/private" + path
        }
        return path
    }

    static func componentsAreSafe(_ path: String) -> Bool {
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            guard let identity = CleanSourceIdentity.capture(current), identity.mode & S_IFMT != S_IFLNK else { return false }
        }
        return true
    }

    private static func openDirectory(_ path: String) -> Int32 {
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        for part in path.split(separator: "/") {
            let next = openat(descriptor, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(descriptor)
            guard next >= 0 else { return -1 }
            descriptor = next
        }
        return descriptor
    }

    private static func protectedLocation(_ path: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let roots = ["/System", "/bin", "/sbin", "/usr", "/private/etc", home + "/.ssh", home + "/.gnupg",
                     home + "/Library/Keychains", home + "/.Trash"]
        return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
            || ScannerService.protectedPaths.map(canonicalSystemPath).contains(path) || path == home
    }

    private static func projectRefusal(_ path: String, open: Set<String>) -> String? {
        var directory = path
        for _ in 0..<64 {
            let marker = directory + "/.git"
            if let identity = CleanSourceIdentity.capture(marker) {
                if open.contains(CleanPolicy.normalized(directory)) || open.contains(directory) {
                    return "The project is active in a running process"
                }
                let gitDirectory: String
                if identity.mode & S_IFMT == S_IFDIR {
                    gitDirectory = marker
                } else if identity.mode & S_IFMT == S_IFREG,
                          let value = try? String(contentsOfFile: marker, encoding: .utf8), value.hasPrefix("gitdir: ") {
                    let target = String(value.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                    gitDirectory = target.hasPrefix("/") ? target : directory + "/" + target
                } else { return "Cannot verify the project metadata" }
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: gitDirectory) else {
                    return "Cannot inspect the project state"
                }
                if entries.contains(where: { $0.hasSuffix(".lock") || ["rebase-apply", "rebase-merge", "MERGE_HEAD", "CHERRY_PICK_HEAD", "BISECT_LOG"].contains($0) }) {
                    return "A Git operation is active"
                }
                return nil
            }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory || parent == "/" { break }
            directory = parent
        }
        return nil
    }

    private func failure(_ artifact: Artifact, _ message: String) -> DeleteResult {
        DeleteResult(path: artifact.path, name: artifact.name, size: artifact.size, freedBytes: 0, success: false, error: message)
    }

    private func result(_ deleted: [DeleteResult]) -> CleanResult {
        CleanResult(deleted: deleted, totalFreed: deleted.reduce(0) { $0 + $1.freedBytes },
                    failCount: deleted.filter { !$0.success }.count, okCount: deleted.filter(\.success).count)
    }
}

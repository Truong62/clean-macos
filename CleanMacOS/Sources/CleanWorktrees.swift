import Foundation
import Darwin

struct CleanManagedRemovalResult: Sendable {
    var removedPaths: [String] = []
    var keptPaths: [String] = []
    var errors: [String] = []
    var success: Bool { errors.isEmpty && !removedPaths.isEmpty }
}

struct CleanWorktreeCandidate: Identifiable, Sendable {
    let artifact: Artifact
    let metadata: Artifact
    let repository: String
    let head: String
    let branch: String
    let blockedReason: String?
    var id: String { artifact.path }
    var path: String { artifact.path }
    var name: String { artifact.name }
    var size: Int64 { artifact.size }
}

enum CleanManagedPaths {
    static func isPlain(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        for alias in ["/var", "/tmp", "/etc"] where path == alias || path.hasPrefix(alias + "/") {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: alias),
                  target == "private" + alias || target == "/private" + alias else { return false }
        }
        let path = CleanerService.canonicalSystemPath(path)
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            var value = stat()
            guard lstat(current, &value) == 0, value.st_mode & S_IFMT != S_IFLNK else { return false }
        }
        var value = stat()
        return lstat(path, &value) == 0 && value.st_uid == getuid()
    }

    static func busy(_ path: String, paths: Set<String>) -> Bool {
        let target = CleanPolicy.normalized(path)
        return paths.contains { value in
            let value = CleanPolicy.normalized(value)
            return value == target || value.hasPrefix(target + "/")
        }
    }

    static func artifact(_ path: String, name: String, detail: String) -> Artifact {
        var artifact = Artifact(path: path, name: name,
                                size: ScannerService.calculateDirSize(path: path, timeout: 5),
                                category: .developer, description: detail, needsSudo: false)
        artifact.requiresSelection = true
        artifact.scanVerdict = CleanVerdict(tier: .manual, reason: detail)
        return artifact
    }

    static func trash(_ artifact: Artifact) -> CleanResult {
        CleanerService().moveToTrash([artifact])
    }

    static func record(_ artifact: Artifact, result: CleanResult, into outcome: inout CleanManagedRemovalResult) -> Bool {
        guard result.failCount == 0, result.okCount > 0,
              !FileManager.default.fileExists(atPath: artifact.path) else {
            outcome.errors.append(result.deleted.compactMap(\.error).first ?? "Could not move \(artifact.name) to Trash")
            outcome.keptPaths.append(artifact.path)
            return false
        }
        outcome.removedPaths.append(artifact.path)
        return true
    }
}

enum CleanWorktrees {
    static var defaultRoots: [String] {
        [FileManager.default.homeDirectoryForCurrentUser.path]
    }

    static func isSessionManaged(_ path: String) -> Bool {
        let components = path.lowercased().split(separator: "/")
        return components.contains { [".orca", "orca", ".claude", ".codex", ".cursor", ".windsurf", ".worktrees"].contains(String($0)) }
            || path.lowercased().contains("/application support/orca/")
    }

    static func scan(roots: [String] = defaultRoots, openPaths: Set<String>? = OpenFiles.paths()) -> [CleanWorktreeCandidate] {
        var repositories = Set<String>()
        var visited = 0
        func discover(_ path: String, depth: Int) {
            guard !Task.isCancelled, depth <= 6, visited < 20_000, CleanManagedPaths.isPlain(path) else { return }
            visited += 1
            if FileManager.default.fileExists(atPath: path + "/.git") {
                repositories.insert(path)
                return
            }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            for name in names where !name.hasPrefix(".") && !["node_modules", "vendor", "target", "build", "dist", "Library", "Applications"].contains(name) {
                let child = path + "/" + name
                let values = try? URL(fileURLWithPath: child).resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                if values?.isDirectory == true, values?.isPackage != true {
                    discover(child, depth: depth + 1)
                }
            }
        }
        for root in roots { discover(root, depth: 0) }
        var candidates: [String: CleanWorktreeCandidate] = [:]
        for repo in repositories.sorted() {
            let listing = git(repo, ["worktree", "list", "--porcelain", "-z"])
            guard listing.status == 0 else { continue }
            var path: String?
            var head = ""
            var locked = false
            func append() {
                guard let path, candidates[path] == nil, CleanManagedPaths.isPlain(path),
                      let metadata = metadataPath(path) else { return }
                let reason = locked ? "Worktree is locked or prunable" : blockedReason(path: path, metadata: metadata, openPaths: openPaths)
                let artifact = CleanManagedPaths.artifact(path, name: URL(fileURLWithPath: path).lastPathComponent,
                    detail: "Manual review. Keeps the branch; ignored local files and agent sessions are protected.")
                candidates[path] = CleanWorktreeCandidate(artifact: artifact,
                    metadata: CleanManagedPaths.artifact(metadata, name: "Worktree registration", detail: "Git worktree registration"),
                    repository: repo, head: head,
                    branch: git(path, ["symbolic-ref", "--short", "HEAD"]).output.trimmingCharacters(in: .newlines),
                    blockedReason: reason)
            }
            for field in listing.output.split(separator: "\0", omittingEmptySubsequences: false) {
                if field.hasPrefix("worktree ") {
                    append()
                    path = String(field.dropFirst(9))
                    head = ""
                    locked = false
                } else if field.hasPrefix("HEAD ") {
                    head = String(field.dropFirst(5))
                } else if field.hasPrefix("locked") || field.hasPrefix("prunable") {
                    locked = true
                }
            }
            append()
        }
        return candidates.values.sorted { $0.size > $1.size }
    }

    static func remove(_ candidate: CleanWorktreeCandidate, openPaths: () -> Set<String>? = OpenFiles.paths,
                       trash: (Artifact) -> CleanResult = CleanManagedPaths.trash) -> CleanManagedRemovalResult {
        var outcome = CleanManagedRemovalResult()
        guard !Task.isCancelled else {
            outcome.errors.append("Removal was cancelled")
            return outcome
        }
        if let reason = blockedReason(path: candidate.path, metadata: candidate.metadata.path, openPaths: openPaths()) {
            outcome.errors.append(reason)
            return outcome
        }
        guard !Task.isCancelled, metadataPath(candidate.path) == candidate.metadata.path,
              git(candidate.path, ["rev-parse", "HEAD"]).output.trimmingCharacters(in: .whitespacesAndNewlines) == candidate.head,
              git(candidate.path, ["symbolic-ref", "--short", "HEAD"]).output.trimmingCharacters(in: .newlines) == candidate.branch else {
            outcome.errors.append("The worktree registration, branch or commit changed. Scan again.")
            return outcome
        }
        guard CleanManagedPaths.record(candidate.artifact, result: trash(candidate.artifact), into: &outcome) else { return outcome }
        if !Task.isCancelled, let paths = openPaths(), !CleanManagedPaths.busy(candidate.metadata.path, paths: paths),
           CleanManagedPaths.isPlain(candidate.metadata.path),
           let names = try? FileManager.default.contentsOfDirectory(atPath: candidate.metadata.path),
           !names.contains(where: { $0.hasSuffix(".lock") || $0 == "locked" }) {
            _ = CleanManagedPaths.record(candidate.metadata, result: trash(candidate.metadata), into: &outcome)
        } else {
            outcome.keptPaths.append(candidate.metadata.path)
            outcome.errors.append("The worktree is in Trash; its registration was kept because activity could not be verified.")
        }
        return outcome
    }

    private static func metadataPath(_ path: String) -> String? {
        let marker = path + "/.git"
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: marker, isDirectory: &directory), !directory.boolValue,
              CleanManagedPaths.isPlain(marker),
              let text = try? String(contentsOfFile: marker, encoding: .utf8), text.hasPrefix("gitdir: ") else { return nil }
        let raw = String(text.dropFirst(8)).trimmingCharacters(in: .newlines)
        let metadata = URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: path, isDirectory: true)).standardizedFileURL.path
        guard CleanManagedPaths.isPlain(metadata), URL(fileURLWithPath: metadata).deletingLastPathComponent().lastPathComponent == "worktrees",
              let back = try? String(contentsOfFile: metadata + "/gitdir", encoding: .utf8),
              back.trimmingCharacters(in: .newlines) == marker else { return nil }
        return metadata
    }

    private static func blockedReason(path: String, metadata: String, openPaths: Set<String>?) -> String? {
        guard CleanManagedPaths.isPlain(path), CleanManagedPaths.isPlain(metadata) else { return "Path ownership or symbolic links changed" }
        if isSessionManaged(path) { return "Made by Orca or an AI tool. Remove it there so its session closes too" }
        guard let openPaths else { return "Running process activity could not be verified" }
        if CleanManagedPaths.busy(path, paths: openPaths) || CleanManagedPaths.busy(metadata, paths: openPaths) {
            return "A process or terminal is using this worktree"
        }
        let drivers = git(path, ["config", "--includes", "--local", "--get-regexp", "^(filter\\..*\\.(clean|smudge|process)|merge\\..*\\.driver)$"])
        guard drivers.status == 1 else { return "Repository has custom Git filters or merge drivers, or its configuration is unreadable" }
        let branch = git(path, ["symbolic-ref", "--short", "HEAD"])
        let branchName = branch.output.trimmingCharacters(in: .newlines)
        guard branch.status == 0, !branchName.isEmpty else { return "Detached worktree is protected" }
        let defaults = git(path, ["for-each-ref", "--format=%(symref)", "refs/remotes"])
        guard defaults.status == 0 else { return "The default branch could not be verified" }
        let defaultBranches = defaults.output.split(separator: "\n").compactMap { $0.split(separator: "/").dropFirst(3).joined(separator: "/") }
        if ["main", "master"].contains(branchName) || defaultBranches.contains(branchName) {
            return "The default branch worktree is protected"
        }
        let common = git(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
        guard common.status == 0 else { return "Git metadata could not be verified" }
        let commonPath = common.output.trimmingCharacters(in: .newlines)
        if URL(fileURLWithPath: commonPath).lastPathComponent == ".git",
           CleanManagedPaths.busy(URL(fileURLWithPath: commonPath).deletingLastPathComponent().path, paths: openPaths) {
            return "The main repository is active; its worktree registration is protected"
        }
        for folder in [metadata, commonPath] {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return "Git metadata could not be read" }
            if names.contains(where: { $0.hasSuffix(".lock") || ["locked", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer"].contains($0) }) {
                return "A Git operation or lock is present"
            }
        }
        let submodules = git(path, ["ls-files", "--stage", "-z"])
        guard submodules.status == 0, !submodules.output.split(separator: "\0").contains(where: { $0.hasPrefix("160000 ") }) else {
            return "Worktree contains submodules"
        }
        let status = git(path, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=all"])
        guard status.status == 0, status.output.isEmpty else { return "Worktree contains changed or untracked files" }
        let ignored = git(path, ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"])
        guard ignored.status == 0, ignored.output.isEmpty else { return "Worktree contains ignored local files, such as .env or dependencies" }
        let flags = git(path, ["ls-files", "-v", "-z"])
        guard flags.status == 0, !flags.output.split(separator: "\0").contains(where: { $0.first == "S" || $0.first?.isLowercase == true }) else {
            return "Git has hidden working-file changes or skip-worktree flags"
        }
        let stash = git(path, ["stash", "list", "--format=%H"])
        guard stash.status == 0, stash.output.isEmpty else { return "Repository has saved stashes" }
        let ahead = git(path, ["rev-list", "--count", "HEAD", "--not", "@{upstream}"])
        guard ahead.status == 0, ahead.output.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            return "Worktree has unpushed commits or no upstream branch"
        }
        return nil
    }

    private static func git(_ path: String, _ arguments: [String]) -> CommandResult {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("mackit-git-" + UUID().uuidString)
        let stdout = folder.appendingPathComponent("stdout")
        let stderr = folder.appendingPathComponent("stderr")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: folder) }
            guard fm.createFile(atPath: stdout.path, contents: nil), fm.createFile(atPath: stderr.path, contents: nil) else {
                return CommandResult(status: -1, output: "", error: "Could not prepare Git inspection")
            }
            let output = try FileHandle(forWritingTo: stdout)
            let error = try FileHandle(forWritingTo: stderr)
            defer { try? output.close(); try? error.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", path] + arguments
            var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = error
            try process.run()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning, Date() < deadline, !Task.isCancelled { usleep(10_000) }
            if process.isRunning {
                process.terminate()
                usleep(100_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
                return CommandResult(status: -1, output: "", error: "Git inspection timed out or was cancelled")
            }
            process.waitUntilExit()
            func read(_ url: URL) throws -> String {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 8_388_609) ?? Data()
                guard data.count <= 8_388_608 else { throw CocoaError(.fileReadTooLarge) }
                return String(decoding: data, as: UTF8.self)
            }
            return try CommandResult(status: process.terminationStatus, output: read(stdout), error: read(stderr))
        } catch {
            return CommandResult(status: -1, output: "", error: "Git inspection could not be completed")
        }
    }
}

struct ClaudeProject: Identifiable, Sendable {
    let artifact: Artifact
    let folder: String?
    let lastUsed: Date
    let blockedReason: String?
    var id: String { artifact.path }
    var detail: String {
        let place = folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Unknown folder"
        let gone = folder.map { FileManager.default.fileExists(atPath: $0) } == true ? "" : ", folder no longer exists"
        return "\(place)\(gone), last used \(lastUsed.formatted(.relative(presentation: .named)))"
    }
}

enum ClaudeProjects {
    static var defaultRoot: String { FileManager.default.homeDirectoryForCurrentUser.path + "/.claude/projects" }

    static func scan(root: String = defaultRoot, openPaths: Set<String>? = OpenFiles.paths(), now: Date = .now) -> [ClaudeProject] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return names.compactMap { name -> ClaudeProject? in
            let path = root + "/" + name
            var directory: ObjCBool = false
            guard !Task.isCancelled, FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else { return nil }
            let sessions = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { $0.hasSuffix(".jsonl") }.map { path + "/" + $0 }
            let used = lastUsed(path, sessions: sessions)
            let folder = sessions.sorted { modified($0) > modified($1) }.lazy.compactMap(workingFolder).first
            let label = folder.map { $0 == FileManager.default.homeDirectoryForCurrentUser.path ? "Home folder" : URL(fileURLWithPath: $0).lastPathComponent } ?? name
            let artifact = CleanManagedPaths.artifact(path, name: label, detail: "Claude Code chat history and memory")
            return ClaudeProject(artifact: artifact, folder: folder, lastUsed: used,
                                 blockedReason: blockedReason(path, lastUsed: used, openPaths: openPaths, now: now))
        }
        .sorted { $0.artifact.size > $1.artifact.size }
    }

    static func remove(_ project: ClaudeProject, openPaths: () -> Set<String>? = OpenFiles.paths,
                       trash: (Artifact) -> CleanResult = CleanManagedPaths.trash) -> CleanManagedRemovalResult {
        var outcome = CleanManagedRemovalResult()
        let sessions = ((try? FileManager.default.contentsOfDirectory(atPath: project.artifact.path)) ?? []).map { project.artifact.path + "/" + $0 }
        if let reason = blockedReason(project.artifact.path, lastUsed: lastUsed(project.artifact.path, sessions: sessions), openPaths: openPaths(), now: .now) {
            outcome.errors.append(reason)
            return outcome
        }
        _ = CleanManagedPaths.record(project.artifact, result: trash(project.artifact), into: &outcome)
        return outcome
    }

    private static func blockedReason(_ path: String, lastUsed: Date, openPaths: Set<String>?, now: Date) -> String? {
        guard CleanManagedPaths.isPlain(path) else { return "Path ownership or symbolic links changed" }
        guard let openPaths else { return "Running process activity could not be verified" }
        if CleanManagedPaths.busy(path, paths: openPaths) { return "Claude Code is using this project" }
        if now.timeIntervalSince(lastUsed) < 86_400 { return "Used in the last day, so it is kept" }
        return nil
    }

    private static func lastUsed(_ path: String, sessions: [String]) -> Date {
        ([path] + sessions).map(modified).max() ?? .distantPast
    }

    private static func modified(_ path: String) -> Date {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
    }

    private static func workingFolder(_ session: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: session) else { return nil }
        defer { try? handle.close() }
        let text = String(decoding: (try? handle.read(upToCount: 65_536)) ?? Data(), as: UTF8.self)
        guard let range = text.range(of: #""cwd":"([^"]*)""#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst(7).dropLast())
    }
}

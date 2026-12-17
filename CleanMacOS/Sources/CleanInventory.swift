import AppKit
import Foundation

enum CleanInventory {
    static func load(progress: CLIProgress) async throws -> [CleanItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let userTemp = darwinFolder(_CS_DARWIN_USER_TEMP_DIR), userCache = darwinFolder(_CS_DARWIN_USER_CACHE_DIR)
        let folders = ["\(home)/Library/Caches", "\(home)/Library/Caches/Google", "\(home)/.cache", userCache, userTemp]
            + CleanPolicy.sharedTempFolders + CleanPolicy.systemFolders
        async let scanned = ScannerService().scan(rootPath: home).0
        let children = folders.flatMap { folder in contents(of: folder).filter { !folders.contains($0.path) } }
        let found = try await scanned.filter { artifact in
            !folders.contains { isSame($0, artifact.path) } && artifact.path != "/tmp"
                && !artifact.path.hasPrefix("\(home)/.cache/") && artifact.reclaim.commandString?.hasPrefix("docker") != true
        }
        let apps = NSWorkspace.shared.runningApplications.flatMap {
            CleanPolicy.names(ofAppWith: $0.bundleIdentifier, title: $0.localizedName)
        }
        let context = CleanContext(home: home, userTemp: userTemp, userCache: userCache, runningApps: Set(apps), now: .now,
                                   project: GitProject.state(of:))
        let openPaths = OpenFiles.paths()
        let artifacts = found + children + DockerCache.artifacts()
        let patterns = ScannerService.patternMap()
        let lock = NSLock()
        var next = 0
        var items = [CleanItem?](repeating: nil, count: artifacts.count)
        progress.begin("Checking what is safe to remove", total: artifacts.count)
        DispatchQueue.concurrentPerform(iterations: min(12, artifacts.count)) { _ in
            while true {
                let index = lock.withLock { defer { next += 1 }; return next }
                guard index < artifacts.count else { return }
                autoreleasepool {
                    var artifact = artifacts[index]
                    var facts = ItemFacts()
                    let child = found.count..<(found.count + children.count) ~= index
                    if !artifact.reclaim.isCommand, patterns[artifact.name] == nil {
                        let inspection = FolderInspector.measure(artifact.path)
                        facts = inspection.facts
                        facts.isOpen = openPaths.contains(CleanPolicy.normalized(artifact.path))
                        if child { artifact.size = inspection.size }
                    } else if child {
                        artifact.size = ScannerService.calculateDirSize(path: artifact.path, timeout: 30)
                    }
                    let verdict = CleanPolicy.verdict(for: artifact, facts: facts, in: context)
                    lock.withLock { items[index] = CleanItem(artifact: artifact, verdict: verdict) }
                    progress.advance()
                }
            }
        }
        return grouped(items.compactMap { $0 }, in: folders).sorted { $0.artifact.size > $1.artifact.size }
    }

    static func grouped(_ items: [CleanItem], in folders: [String]) -> [CleanItem] {
        let isLarge = { (item: CleanItem) in item.artifact.size >= CleanAgent.minBytes || item.artifact.reclaim.isCommand }
        let small = Dictionary(grouping: items.filter { !isLarge($0) && [.safe, .system].contains($0.verdict.tier) }) {
            ($0.artifact.path as NSString).deletingLastPathComponent
        }
        return items.filter(isLarge) + folders.compactMap { folder in
            guard let members = small[folder], let first = members.first else { return nil }
            let size = members.reduce(0) { $0 + $1.artifact.size }
            let artifact = Artifact(path: "\(folder)/*", name: "Small items", size: size, category: first.artifact.category,
                                    description: "\(members.count) small items", needsSudo: first.artifact.needsSudo)
            return CleanItem(artifact: artifact, verdict: first.verdict, members: members.map(\.artifact))
        }
    }

    private static func contents(of folder: String) -> [Artifact] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.map { name in
            let path = "\(folder)/\(name)"
            return Artifact(path: path, name: name, size: 0, category: .system, description: "Inside \(folder)",
                            needsSudo: CleanPolicy.systemFolders.contains(folder))
        }
    }

    private static func isSame(_ lhs: String, _ rhs: String) -> Bool {
        CleanPolicy.normalized(lhs) == CleanPolicy.normalized(rhs)
    }

    private static func darwinFolder(_ name: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        confstr(name, &buffer, buffer.count)
        return (String(cString: buffer) as NSString).standardizingPath
    }
}

enum FolderInspector {
    static func inspect(_ path: String) -> ItemFacts {
        measure(path).facts
    }

    static func measure(_ path: String) -> (facts: ItemFacts, size: Int64) {
        var facts = ItemFacts()
        var size: Int64 = 0
        let parent = (path as NSString).deletingLastPathComponent
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { free(arguments[0]) }
        guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return (ItemFacts(isUnreadable: true), 0) }
        defer { fts_close(tree) }
        while let entry = fts_read(tree)?.pointee {
            let kind = Int32(entry.fts_info)
            if kind == FTS_DP { continue }
            guard ![FTS_DNR, FTS_ERR, FTS_NS].contains(kind), let status = entry.fts_statp?.pointee else {
                facts.isUnreadable = true
                continue
            }
            if entry.fts_level == 0 && kind != FTS_D {
                var directory: ObjCBool = false
                FileManager.default.fileExists(atPath: path, isDirectory: &directory)
                if !directory.boolValue { size = ScannerService.physicalSize(path: path) }
            } else if kind == FTS_F && entry.fts_level <= 50 {
                size += status.st_blocks * 512
            }
            let name = String(cString: entry.fts_path + Int(entry.fts_pathlen - entry.fts_namelen))
            if entry.fts_level == 0 { facts.isOwnedByUser = status.st_uid == getuid() }
            if status.st_mode & S_IFMT == S_IFSOCK { facts.hasSocket = true }
            if entry.fts_level > 0 && name == ".git" { facts.hasGitClone = true }
            if kind != FTS_D, !facts.hasSignInData, CleanPolicy.isSignInFile(name),
               CleanPolicy.isSignInFile(String(String(cString: entry.fts_path).dropFirst(parent.count + 1))) {
                facts.hasSignInData = true
            }
            facts.lastChange = max(facts.lastChange, Date(timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec)))
        }
        return (facts, size)
    }
}

enum OpenFiles {
    static func paths() -> Set<String> {
        let output = CommandRunner.run("/usr/sbin/lsof", ["-nP", "-w", "-u", NSUserName(), "-Fn"]).output
        var paths: Set<String> = []
        for line in output.split(separator: "\n") where line.hasPrefix("n/") {
            var path = CleanPolicy.normalized(String(line.dropFirst()))
            while path.count > 1, paths.insert(path).inserted { path = (path as NSString).deletingLastPathComponent }
        }
        return paths
    }
}

enum DockerCache {
    static func artifacts() -> [Artifact] {
        let docker = DockerService()
        guard let tool = docker.dockerBinary(), let usage = docker.usage() else { return [] }
        let dangling = CommandRunner.run(tool, ["images", "-f", "dangling=true", "--format", "{{.Size}}"]).output
            .split(separator: "\n").reduce(Int64(0)) { $0 + DockerService.parseSize(String($1)) }
        return [("Docker build cache", usage.buildCacheReclaimable, ["builder", "prune", "-af"]),
                ("Docker dangling images", dangling, ["image", "prune", "-f"])].filter { $0.1 > 0 }.map { name, size, arguments in
            let command = ReclaimStrategy.command(tool: tool, args: arguments)
            return Artifact(path: command.commandString ?? name, name: name, size: size, category: .developer,
                            description: "Keeps containers, volumes and tagged images", needsSudo: false, reclaim: command)
        }
    }
}

enum GitProject {
    static func state(of path: String) -> ProjectState? {
        let parent = (path as NSString).deletingLastPathComponent
        let git = { (arguments: [String]) in CommandRunner.run("/usr/bin/git", ["-C", parent] + arguments) }
        let index = git(["rev-parse", "--path-format=absolute", "--git-path", "index"])
        guard index.status == 0,
              let lastUsed = try? FileManager.default.attributesOfItem(
                atPath: index.output.trimmingCharacters(in: .newlines))[.modificationDate] as? Date
        else { return nil }
        let tracked = git(["ls-files", "--", path])
        return ProjectState(hasTrackedFiles: tracked.status != 0 || !tracked.output.isEmpty,
                            isIgnored: git(["check-ignore", "-q", path]).status == 0, lastUsed: lastUsed)
    }
}

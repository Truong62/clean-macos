import AppKit
import Foundation
import os

enum CleanInventory {
    static func load(progress: CLIProgress) async throws -> [CleanItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let userTemp = darwinFolder(_CS_DARWIN_USER_TEMP_DIR), userCache = darwinFolder(_CS_DARWIN_USER_CACHE_DIR)
        let folders = ["\(home)/Library/Caches", "\(home)/Library/Caches/Google", "\(home)/.cache", userCache, userTemp]
            + CleanPolicy.sharedTempFolders + CleanPolicy.systemFolders
        let observations = OSAllocatedUnfairLock(initialState: [String: ItemFacts]())
        let excluded: @Sendable (String) -> Bool = { path in
            folders.contains { isSame($0, path) } || path == "/tmp" || path.hasPrefix("\(home)/.cache/")
        }
        let patterns = ScannerService.patternMap()
        let open = Task.detached { OpenFiles.paths() }
        async let docker = DockerCache.artifacts()
        async let scanned = ScannerService().scan(rootPath: home, openPaths: open, fixedSize: { artifact in
            if excluded(artifact.path) { return 0 }
            if artifact.isPersonalData { return nil }
            let result = FolderInspector.measure(artifact.path)
            observations.withLock { $0[artifact.path] = result.facts }
            return result.size
        }).0
        progress.begin("Looking in app caches")
        let paths = folders.flatMap { folder in contents(of: folder).filter { !folders.contains($0.path) } }
        let children = ScannerService.parallelMap(paths) { item in
            var child = item
            if patterns[item.name] == nil {
                let result = FolderInspector.measure(item.path)
                observations.withLock { $0[item.path] = result.facts }
                child.size = result.size
                progress.found(result.size)
            } else {
                var directory: ObjCBool = false
                FileManager.default.fileExists(atPath: item.path, isDirectory: &directory)
                child.size = directory.boolValue ? ScannerService.calculateDirSize(path: item.path, timeout: 30)
                    : ScannerService.physicalSize(path: item.path)
            }
            return child
        }
        let found = try await scanned.filter { artifact in
            guard !excluded(artifact.path), artifact.reclaim.commandString?.hasPrefix("docker") != true else { return false }
            return artifact.scanVerdict != nil || artifact.size >= CleanAgent.minBytes || artifact.reclaim.isCommand
                || folders.contains((artifact.path as NSString).deletingLastPathComponent)
        }
        let apps = NSWorkspace.shared.runningApplications.flatMap {
            CleanPolicy.names(ofAppWith: $0.bundleIdentifier, title: $0.localizedName)
        }
        let context = CleanContext(home: home, userTemp: userTemp, userCache: userCache, runningApps: Set(apps), now: .now,
                                   project: GitProject.state(of:))
        let openPaths = await open.value
        let artifacts = await found + children + docker
        let inspected = observations.withLock { $0 }
        progress.begin("Checking what is safe to remove", total: artifacts.count)
        let items = ScannerService.parallelMap(artifacts) { artifact in
            defer { progress.advance() }
            if let verdict = artifact.scanVerdict {
                return CleanItem(artifact: artifact, verdict: verdict, members: artifact.isGroup ? artifact.targets : [])
            }
            var facts = ItemFacts()
            if !artifact.isPersonalData, !artifact.reclaim.isCommand, patterns[artifact.name] == nil {
                facts = inspected[artifact.path] ?? FolderInspector.inspect(artifact.path)
                facts.isOpen = openPaths?.contains(CleanPolicy.normalized(artifact.path)) ?? true
            }
            let verdict = CleanPolicy.verdict(for: artifact, facts: facts, in: context)
            var checked = artifact
            checked.scanVerdict = verdict
            return CleanItem(artifact: checked, verdict: verdict)
        }
        return grouped(items, in: folders).flatMap { item -> [CleanItem] in
            guard item.verdict.tier == .review, !item.members.isEmpty else { return [item] }
            return item.members.map { CleanItem(artifact: $0, verdict: $0.scanVerdict ?? item.verdict) }
        }.sorted { $0.artifact.size > $1.artifact.size }
    }

    static func grouped(_ items: [CleanItem], in folders: [String]) -> [CleanItem] {
        let items = items.flatMap { item -> [CleanItem] in
            guard item.artifact.path == "mackit:temporary" else { return [item] }
            return CleanTier.allCases.compactMap { tier in
                let children = item.members.filter { $0.scanVerdict?.tier == tier }
                guard let group = DeepScan.group(children, name: item.artifact.name, key: "temporary/" + tier.rawValue,
                                                detail: item.artifact.description), let verdict = group.scanVerdict else { return nil }
                return CleanItem(artifact: group, verdict: verdict, members: children)
            }
        }
        let isLarge = { (item: CleanItem) in item.artifact.scanVerdict != nil || item.artifact.size >= CleanAgent.minBytes || item.artifact.reclaim.isCommand }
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
            return Artifact(path: path, name: name, size: 0, category: folder.contains("Caches") || folder.hasSuffix(".cache") ? .caches : .system, description: "Inside \(folder)",
                            needsSudo: CleanPolicy.systemFolders.contains(folder))
        }
    }

    private static func isSame(_ lhs: String, _ rhs: String) -> Bool {
        CleanPolicy.normalized(lhs) == CleanPolicy.normalized(rhs)
    }

    static func darwinFolder(_ name: Int32) -> String {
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
            if status.st_uid != getuid() { facts.isOwnedByUser = false }
            if status.st_mode & S_IFMT == S_IFSOCK { facts.hasSocket = true }
            if entry.fts_level > 0 && name == ".git" { facts.hasGitClone = true }
            if kind != FTS_D, !facts.hasSignInData, CleanPolicy.isSignInName(name.lowercased()),
               CleanPolicy.isSignInFile(String(String(cString: entry.fts_path).dropFirst(parent.count + 1))) {
                facts.hasSignInData = true
            }
            facts.lastChange = max(facts.lastChange, Date(timeIntervalSince1970: TimeInterval(status.st_mtimespec.tv_sec)))
        }
        return (facts, size)
    }
}

enum OpenFiles {
    static func paths() -> Set<String>? {
        let result = CleanStorageCommandRunner(timeout: 15).run("/usr/sbin/lsof", ["-nP", "-w", "-u", NSUserName(), "-Fn"])
        guard result.status == 0, result.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let output = result.output
        var paths: Set<String> = []
        for line in output.split(separator: "\n") where line.hasPrefix("n/") {
            var path = CleanPolicy.normalized(String(line.dropFirst()))
            while path.count > 1, paths.insert(path).inserted { path = (path as NSString).deletingLastPathComponent }
        }
        return paths.isEmpty ? nil : paths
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

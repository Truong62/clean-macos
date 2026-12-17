import AppKit
import Foundation

struct DeepScan {
    let home: String
    let darwin: String
    var root = ""
    let now: Date
    let running: Set<String>
    let launches: [String: Date]
    let processes: [String]?
    let open: Set<String>?
    var privateBytes: (String, [String]) -> Int64 = privateSize

    static func current(open: Set<String>?) -> DeepScan {
        let apps = NSWorkspace.shared.runningApplications
        let running = apps.flatMap { CleanPolicy.names(ofAppWith: $0.bundleIdentifier, title: $0.localizedName) }
        var launches: [String: Date] = [:]
        for app in apps {
            if let id = app.bundleIdentifier, let start = app.launchDate { launches[id] = min(launches[id] ?? start, start) }
        }
        let ps = CommandRunner.run("/bin/ps", ["-Aww", "-o", "pid=,args="])
        let commands = ps.output.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard let first = parts.first, let pid = pid_t(first), parts.count == 2 else { return nil }
            return (SecurityScan.executablePath(pid) ?? "") + " " + parts[1]
        }
        let base = (CleanInventory.darwinFolder(_CS_DARWIN_USER_CACHE_DIR) as NSString).deletingLastPathComponent
        return DeepScan(home: FileManager.default.homeDirectoryForCurrentUser.path, darwin: base, now: Date(), running: Set(running),
                        launches: launches, processes: ps.status == 0 && !commands.isEmpty ? commands : nil, open: open)
    }

    func scan() async -> [Artifact] {
        async let caches = applicationCaches()
        async let copies = browserCopies()
        async let tools = oldVersions()
        async let packages = packageCaches()
        async let other = otherLocations()
        return await caches + copies + tools + packages + other
    }

    private func entries(_ path: String) -> [String] {
        guard directory(path) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    private func info(_ path: String) -> stat? {
        var value = stat()
        guard lstat(path, &value) == 0 else { return nil }
        return value
    }

    private func directory(_ path: String) -> Bool {
        guard let status = info(path) else { return false }
        return status.st_mode & S_IFMT == S_IFDIR
    }

    private func inside(_ path: String, _ base: String) -> Bool {
        if base.isEmpty { return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return resolved == URL(fileURLWithPath: base).resolvingSymlinksInPath().path + path.dropFirst(base.count)
    }

    private func busy(_ path: String) -> Bool {
        open?.contains(CleanPolicy.normalized(path)) ?? true
    }

    private func item(_ path: String, _ name: String, _ detail: String, category: ArtifactCategory = .caches,
                      admin: Bool = false, personal: Bool = false, chromium: Bool = false, inUse: Bool = false,
                      bytes: Int64? = nil, spare: Bool = false) -> Artifact? {
        guard let status = info(path), [S_IFREG, S_IFDIR].contains(status.st_mode & S_IFMT) else { return nil }
        let base = path.hasPrefix(home + "/") ? home : path.hasPrefix(darwin + "/") ? darwin : root
        guard inside(path, base) else { return nil }
        var facts = ItemFacts()
        let size: Int64
        if let bytes {
            size = bytes
        } else {
            let measurement = FolderInspector.measure(path)
            facts = measurement.facts
            size = measurement.size
        }
        guard size > 0 || spare else { return nil }
        facts.isOpen = busy(path) || inUse
        facts.regularFile = status.st_mode & S_IFMT == S_IFREG
        facts.chromiumCache = chromium
        facts.spareClone = spare
        let policyPath = !root.isEmpty && base == root ? String(path.dropFirst(root.count)) : path
        let context = CleanContext(home: home, userTemp: darwin + "/T", userCache: darwin + "/C", runningApps: running, now: now) { _ in nil }
        let candidate = Artifact(path: policyPath, name: (path as NSString).lastPathComponent, size: size, category: category,
                                 description: detail, needsSudo: admin, isPersonalData: personal)
        let found = CleanPolicy.verdict(for: candidate, facts: facts, in: context)
        if found.tier == .manual && !personal { return nil }
        let verdict = found.reason == CleanPolicy.unknownReason ? CleanVerdict(tier: found.tier, reason: detail) : found
        let isUsed = facts.isOpen || verdict.reason == CleanPolicy.runningReason
        return Artifact(path: path, name: name, size: size, category: category, description: detail, needsSudo: admin,
                        warning: verdict.tier == .review ? (isUsed ? verdict.reason : detail) : nil,
                        isPersonalData: personal, scanVerdict: verdict, requiresSelection: verdict.tier == .review && !isUsed)
    }

    static func group(_ children: [Artifact], name: String, key: String, detail: String) -> Artifact? {
        guard let first = children.first else { return nil }
        let risk = children.first { $0.scanVerdict?.tier == .review } ?? first
        return Artifact(path: "mackit:" + key, name: name, size: children.reduce(0) { $0 + $1.size }, category: first.category,
                        description: detail, needsSudo: first.needsSudo, warning: risk.warning, children: children,
                        scanVerdict: risk.scanVerdict, isGroup: true, requiresSelection: children.contains(where: \.requiresSelection))
    }

    private func applicationCaches() -> [Artifact] {
        var groups: [String: [Artifact]] = [:]
        func walk(_ path: String, depth: Int) {
            guard depth < 5 else { return }
            let siblings = entries(path)
            for name in siblings where !CleanPolicy.protectedStorage.contains(name) {
                let child = path + "/" + name
                guard directory(child) else { continue }
                let relative = String(child.dropFirst(home.count + 1))
                let chromium = name == "Cache" && (directory(child + "/Cache_Data") ||
                    (info(child + "/index") != nil && info(child + "/data_0") != nil) ||
                    siblings.contains { ["Code Cache", "GPUCache", "Local Storage"].contains($0) && directory(path + "/" + $0) })
                if let owner = CleanPolicy.supportOwner(relative, chromium: chromium) {
                    if let row = item(child, name, "Files that \(owner) can rebuild.", chromium: chromium) {
                        groups[owner, default: []].append(row)
                    }
                } else if name != "Cache" {
                    walk(child, depth: depth + 1)
                }
            }
        }
        let support = home + "/Library/Application Support"
        if inside(support, home) { walk(support, depth: 0) }
        let containers = home + "/Library/Containers"
        for app in entries(containers) {
            let folder = containers + "/" + app + "/Data/Library/Application Support"
            if directory(folder), inside(folder, home) { walk(folder, depth: 0) }
        }
        return groups.keys.sorted().compactMap { owner in
            let label = ["Code": "VS Code", "orca": "Orca", "discord": "Discord"][owner] ?? owner
            return Self.group(groups[owner] ?? [], name: label + " caches", key: "cache/" + owner, detail: "Files that \(label) can rebuild.")
        }
    }

    private func packageCaches() -> [Artifact] {
        let downloads = [
            (".npm/_npx", "Temporary npm tools"), (".npm/_logs", "npm logs"), (".bun/install/cache", "Bun downloads"),
            (".nvm/.cache", "Node downloads"), (".yarn/berry/cache", "Yarn packages"), ("Library/pnpm/store", "pnpm packages"),
            ("Library/iTunes/iPhone Software Updates", "iPhone software updates"),
            ("Library/iTunes/iPad Software Updates", "iPad software updates"),
            ("Library/Application Support/com.apple.wallpaper/aerials/videos", "Video wallpapers")
        ]
        return ScannerService.parallelMap(downloads, workers: 4) { path, name -> Artifact? in
            let full = home + "/" + path
            guard directory(full) else { return nil }
            let used = path == ".npm/_npx" && (processes?.contains { $0.contains(full) } ?? true)
            let detail = name.hasSuffix("packages") ? "Projects may still read these files directly." :
                name == "Video wallpapers" ? "You may still use these videos as wallpaper." : "These files can be downloaded or created again."
            return item(full, name, detail, inUse: used)
        }.compactMap { $0 }
    }

    private func otherLocations() -> [Artifact] {
        var rows: [Artifact] = []
        func add(_ row: Artifact?) { if let row { rows.append(row) } }
        let ignored = [".cache", ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config"]
        for app in entries(home) where app.hasPrefix(".") && !ignored.contains(app) {
            let base = home + "/" + app
            guard directory(base) else { continue }
            for name in entries(base) where ["cache", "Cache", ".cache"].contains(name) {
                let path = base + "/" + name
                if path != home + "/.nvm/.cache", directory(path) { add(item(path, String(app.dropFirst()) + " cache", "Check whether this app still needs these files.")) }
            }
        }
        let containers = home + "/Library/Containers"
        var temporary: [Artifact] = []
        for app in entries(containers) {
            let folder = containers + "/" + app + "/Data/tmp"
            guard directory(folder), inside(folder, home) else { continue }
            for name in entries(folder) {
                if let row = item(folder + "/" + name, name, "This app may still need these temporary files.", category: .system) {
                    temporary.append(row)
                }
            }
        }
        add(Self.group(temporary, name: "Temporary files of apps", key: "temporary", detail: "Short-lived files created by apps."))
        let downloads = home + "/Downloads"
        for name in entries(downloads) {
            let file = downloads + "/" + name
            guard let metadata = info(file), metadata.st_mode & S_IFMT == S_IFREG,
                  CleanPolicy.oldDownload(name, age: now.timeIntervalSince1970 - Double(metadata.st_mtimespec.tv_sec), open: busy(file)) else { continue }
            add(item(file, name, "An old installer or unfinished download you may still want.", category: .system))
        }
        for name in entries(root + "/Applications") where name.hasPrefix("Install macOS") && name.hasSuffix(".app") {
            let path = root + "/Applications/" + name
            if directory(path) { add(item(path, name, "A macOS installer. Keep it if you plan to install this version.", category: .system, personal: true)) }
        }
        let groups = home + "/Library/Group Containers"
        func telegram(_ path: String) {
            for name in entries(path) {
                let child = path + "/" + name
                guard directory(child) else { continue }
                if child.hasSuffix("/postbox/media") {
                    add(item(child, "Telegram media", "Downloaded photos and videos you may want to keep.", category: .media))
                } else { telegram(child) }
            }
        }
        for name in entries(groups) where name.hasSuffix(".ru.keepcoder.Telegram") {
            telegram(groups + "/" + name)
        }
        let captures = groups + "/group.com.apple.screencapture/ScreenRecordings"
        for name in entries(captures) {
            add(item(captures + "/" + name, "Unsaved screen recording", "A screen recording that was never saved", category: .personal, personal: true))
        }
        for name in entries(root + "/private/var/log") where CleanPolicy.rotated(name) {
            let path = root + "/private/var/log/" + name
            if let status = info(path), status.st_mode & S_IFMT == S_IFREG {
                add(item(path, name, "An archived system log.", category: .system, admin: true))
            }
        }
        for name in entries(root + "/Library/Logs") {
            add(item(root + "/Library/Logs/" + name, name, "Logs saved by apps for troubleshooting.", category: .system, admin: true))
        }
        return rows
    }
}

extension DeepScan {
    private func oldVersions() -> [Artifact] {
        guard let processes else { return [] }
        var rows: [Artifact] = []
        func versions(_ directoryPath: String, tool: String, label: String, current: String) -> [Artifact] {
            guard inside(directoryPath, home), let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else { return [] }
            let active = URL(fileURLWithPath: current).resolvingSymlinksInPath().path
            guard active.hasPrefix(directoryPath + "/"), FileManager.default.fileExists(atPath: active) else { return [] }
            let command = URL(fileURLWithPath: home + "/.local/bin/" + tool).resolvingSymlinksInPath().path
            let names = entries(directoryPath).filter { $0.first?.isNumber == true || $0.hasPrefix("v") && $0.dropFirst().first?.isNumber == true }
            let newest = names.max { $0.compare($1, options: .numeric) == .orderedAscending }
            let references = [active, command, target] + processes
            var kept = Set<String>()
            var candidates: [(String, String, String?)] = []
            for name in names {
                let path = directoryPath + "/" + name
                var data = path
                var link: String?
                if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                    guard tool == "claude", destination.hasPrefix("bundles/"), !destination.split(separator: "/").contains(".."),
                          let folder = destination.split(separator: "/").dropFirst().first else { continue }
                    data = directoryPath + "/bundles/" + folder
                    guard directory(data), inside(data, home), URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(data + "/") else { continue }
                    link = path
                }
                if name == newest || references.contains(where: { $0.contains(path) || $0.contains(data) }) {
                    kept.insert(data)
                } else {
                    candidates.append((name, data, link))
                }
            }
            let counts = Dictionary(grouping: candidates, by: { $0.1 })
            return candidates.compactMap { name, data, link in
                guard counts[data]?.count == 1, !kept.contains(data), !busy(data), var row = item(data, label + " " + name,
                    "Keep this version if a project still needs it.", category: .developer) else { return nil }
                row.versionLink = link
                return row
            }
        }
        for (tool, label) in [("claude", "Claude Code"), ("cursor-agent", "Cursor Agent"), ("codex", "Codex")] {
            var items: [Artifact] = []
            if tool == "codex" {
                let packages = home + "/.codex/packages"
                for package in entries(packages) {
                    let base = packages + "/" + package
                    items += versions(base + "/releases", tool: tool, label: label, current: base + "/current")
                }
            } else {
                items = versions(home + "/.local/share/" + tool + "/versions", tool: tool, label: label, current: home + "/.local/bin/" + tool)
            }
            if let group = Self.group(items, name: "Old " + label + " versions", key: "versions/" + tool, detail: "Older versions that are no longer running.") {
                rows.append(group)
            }
        }
        return rows
    }

    private static func version(_ bundle: String) -> String? {
        guard let data = FileManager.default.contents(atPath: bundle + "/Contents/Info.plist"),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return dict["CFBundleVersion"] as? String ?? dict["CFBundleShortVersionString"] as? String
    }

    private func browserCopies() -> [Artifact] {
        let folder = darwin + "/X"
        var groups: [Artifact] = []
        for name in entries(folder) where name.hasSuffix(".code_sign_clone") {
            let id = String(name.dropLast(".code_sign_clone".count))
            let path = folder + "/" + name
            let copies = entries(path).compactMap { child -> (path: String, date: Date)? in
                let copy = path + "/" + child
                guard child.hasPrefix("code_sign_clone."), directory(copy), let status = info(copy) else { return nil }
                return (copy, Date(timeIntervalSince1970: Double(status.st_birthtimespec.tv_sec) + Double(status.st_birthtimespec.tv_nsec) / 1e9))
            }.sorted { $0.date > $1.date }
            let cutoff = launches[id] ?? now.addingTimeInterval(-CleanPolicy.tempIdleInterval)
            var retained = Set<String>()
            var eligible: [(path: String, version: String)] = []
            var browser = ""
            for copy in copies {
                let contents = entries(copy.path)
                guard contents.count == 1, let bundle = contents.first, bundle.hasSuffix(".app.bundle"),
                      directory(copy.path + "/" + bundle), let version = Self.version(copy.path + "/" + bundle) else { continue }
                let app = String(bundle.dropLast(".bundle".count))
                let newest = browser.isEmpty
                if newest {
                    browser = String(app.dropLast(4))
                    for base in [root, home] {
                        if let installed = Self.version(base + "/Applications/" + app) { retained.insert(installed) }
                    }
                }
                guard !newest, copy.date < cutoff, !busy(copy.path) else {
                    retained.insert(version)
                    continue
                }
                eligible.append((copy.path, version))
            }
            var layouts: [String: [String]] = [:]
            for copy in eligible where layouts[copy.version] == nil {
                let names = FileManager.default.subpaths(atPath: copy.path) ?? []
                layouts[copy.version] = names.filter { !directory(copy.path + "/" + $0) }
            }
            let jobs = eligible.map { ($0.path, $0.version, retained.insert($0.version).inserted) }
            let items = ScannerService.parallelMap(jobs, workers: 4) { path, version, first in
                let size = first ? ScannerService.calculateDirSize(path: path, timeout: 30) : privateBytes(path, layouts[version] ?? [])
                return item(path, browser + " " + version, "An unused copy left by the browser.", bytes: size, spare: true)
            }.compactMap { $0 }
            if let group = Self.group(items, name: "Old " + browser + " copies", key: "copies/" + id, detail: "Left behind after updates. The browser no longer uses them.") {
                groups.append(group)
            }
        }
        return groups
    }

    static func privateSize(_ path: String, layout: [String]) -> Int64 {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var bytes: Int64 = 0
        var result = [UInt32](repeating: 0, count: 3)
        for child in layout {
            if getattrlist(path + "/" + child, &attributes, &result, 12, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0, result[0] == 12 {
                bytes += Int64(result[1]) + (Int64(result[2]) << 32)
            }
        }
        return bytes
    }
}

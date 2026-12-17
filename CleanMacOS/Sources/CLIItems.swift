import AppKit

extension ScanReport.Item {
    static func key(_ path: String) -> String {
        var value = path.utf8.reduce(UInt64(14_695_981_039_346_656_037)) {
            ($0 ^ UInt64($1)) &* 1_099_511_628_211
        }
        let letters = "abcdefghjkmnpqrstuvwxyz"
        return String(
            (0..<5).map { i in
                let alphabet = Array(i == 0 ? letters : letters + "23456789")
                defer { value /= UInt64(alphabet.count) }
                return alphabet[Int(value % UInt64(alphabet.count))]
            })
    }

    init(_ item: CleanItem) {
        let a = item.artifact
        path = a.path
        id = Self.key(path)
        original = a.name
        type = a.category.rawValue
        let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let app =
            a.name.contains(".") && a.category == .caches
            ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: a.name)?.deletingPathExtension()
                .lastPathComponent : nil
        owner =
            app
            ?? (["Caches", ".cache", "C"].contains(folder) || !item.members.isEmpty ? a.name : folder)
        let generic =
            CleanPolicy.selfRebuildingFolders.contains(a.name) || CleanPolicy.cacheNames.contains(a.name)
            || ["build", "dist", "target", "Small items"].contains(a.name)
        let scope = folder == "C" ? "app caches" : folder == "T" ? "temporary files" : folder
        name = app ?? (generic && !folder.isEmpty ? "\(a.name) in \(scope)" : a.name)
        size = a.sizeHuman
        bytes = a.size
        reason = item.verdict.reason
        tier = item.verdict.tier
        description = a.description
        command = a.reclaim.commandString
        changed = Self.date(path) ?? item.members.compactMap { Self.date($0.path) }.max()
        members = item.members.map { Part(path: $0.path, bytes: $0.size) }
    }

    static func date(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    struct Part: Codable {
        let path: String
        let bytes: Int64
    }

    var location: String {
        guard path.hasPrefix("mackit:"), let first = members.first else { return path }
        var directory = (first.path as NSString).deletingLastPathComponent
        while directory.count > 1 && members.contains(where: { !$0.path.hasPrefix(directory + "/") }) {
            directory = (directory as NSString).deletingLastPathComponent
        }
        return directory
    }

    var inside: [Part] {
        var parts = members
        if parts.isEmpty, let names = try? FileManager.default.contentsOfDirectory(atPath: path) {
            parts = ScannerService.parallelMap(names) { name in
                let child = path + "/" + name
                return Part(path: child, bytes: FolderInspector.measure(child).size)
            }
        }
        return Array(parts.sorted { $0.bytes > $1.bytes }.prefix(10))
    }

    var effect: String {
        switch tier {
        case .manual: return "MacKit will keep this item."
        case .review: return "Goes to the Trash."
        case .system: return "Use a verified system-management action in Clean. Generic administrator deletion is unavailable."
        case .safe: return "Goes to the Trash after a fresh safety check. Apps can rebuild caches as needed."
        }
    }

}

extension ScanReport {
    static let file = CleanHistory.defaultFile.deletingLastPathComponent().appendingPathComponent(
        "last-scan.json")

    func save() throws {
        try FileManager.default.createDirectory(
            at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
    }

    static func last() -> Self? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func resolve(_ value: String) throws -> Item {
        let matches = items.filter {
            $0.path == value || $0.id == value.lowercased() || $0.name.lowercased() == value.lowercased()
                || $0.original.lowercased() == value.lowercased()
        }
        guard let first = matches.first else { throw CleanCLIError.notInScan([value]) }
        guard matches.count == 1 else {
            throw CLIProblem(
                "Several items match. Use a unique id or full path.\n"
                    + matches.map {
                        $0.id + "  " + CLITerminal.current.column($0.size, 10, right: true) + "  " + CLITerminal.safe(CLITerminal.shortPath($0.path))
                    }.joined(separator: "\n"))
        }
        return first
    }

    func filtered(_ request: CLIRequest) throws -> [Item] {
        let excluded = try Set((request.flags["except"] ?? []).map { try resolve($0).path })
        var rows = items.filter { item in
            !excluded.contains(item.path) && item.bytes >= (request.minimum ?? 0)
                && (request["type"] ?? item.type) == item.type
                && (request["tier"] ?? item.tier.rawValue) == item.tier.rawValue
                && (request["find"].map {
                    (item.name + " " + item.path).localizedCaseInsensitiveContains($0)
                } ?? true)
        }
        if request["sort"] == "name" {
            rows.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        if request["sort"] == "age" {
            rows.sort { ($0.changed ?? .distantFuture) < ($1.changed ?? .distantFuture) }
        }
        return rows
    }
}

extension CleanInventory {
    static func checked(_ chosen: [CleanItem], open: Set<String>?, context: CleanContext) -> (
        [CleanItem], [CleanReport.Entry]
    ) {
        var ready = [CleanItem]()
        var skipped = [CleanReport.Entry]()
        for item in chosen {
            for a in item.targets {
                var facts = ItemFacts()
                if !a.reclaim.isCommand {
                    facts = FolderInspector.inspect(a.path)
                    facts.isOpen = open?.contains(CleanPolicy.normalized(a.path)) ?? true
                    facts.spareClone =
                        a.scanVerdict?.reason == "An older browser copy that is no longer in use"
                    facts.chromiumCache = FileManager.default.fileExists(atPath: a.path + "/Cache_Data")
                    facts.regularFile =
                        (try? FileManager.default.attributesOfItem(atPath: a.path)[.type] as? FileAttributeType)
                        == .typeRegular
                }
                let verdict = CleanPolicy.verdict(for: a, facts: facts, in: context)
                var reason: String?
                if item.verdict.tier == .manual || verdict.tier == .manual
                    || verdict.tier != item.verdict.tier && item.verdict.tier != .review
                {
                    reason = verdict.reason
                }
                if let link = a.versionLink,
                    !URL(fileURLWithPath: link).resolvingSymlinksInPath().path.hasPrefix(a.path + "/")
                {
                    reason = "The version changed"
                }
                if facts.isUnreadable { reason = "Could not check all files" }
                if a.path.hasPrefix("/")
                    && CleanPolicy.normalized(URL(fileURLWithPath: a.path).resolvingSymlinksInPath().path)
                        != CleanPolicy.normalized(a.path)
                {
                    reason = "The path changed"
                }
                if let reason {
                    skipped.append(.init(path: a.path, size: a.sizeHuman, error: reason, name: a.name))
                } else {
                    ready.append(CleanItem(artifact: a, verdict: item.verdict))
                }
            }
        }
        return (ready, skipped)
    }

    static func recheck(_ items: [CleanItem]) -> ([CleanItem], [CleanReport.Entry]) {
        let open = OpenFiles.paths()
        let apps = NSWorkspace.shared.runningApplications.flatMap {
            CleanPolicy.names(ofAppWith: $0.bundleIdentifier, title: $0.localizedName)
        }
        return checked(
            items, open: open,
            context: CleanContext(
                home: FileManager.default.homeDirectoryForCurrentUser.path,
                userTemp: darwinFolder(_CS_DARWIN_USER_TEMP_DIR),
                userCache: darwinFolder(_CS_DARWIN_USER_CACHE_DIR),
                runningApps: Set(apps), now: .now, project: GitProject.state(of:)))
    }
}

extension CLITerminal {
    static func shortPath(_ path: String) -> String {
        for home in [FileManager.default.homeDirectoryForCurrentUser.path, "/Users/" + NSUserName()] where path == home || path.hasPrefix(home + "/")
        {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

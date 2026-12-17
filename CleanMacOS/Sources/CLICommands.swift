import AppKit

extension CleanCLI {
    static func execute(
        _ r: CLIRequest, progress: CLIProgress, readable: Bool, fromMenu: Bool = false
    ) async throws -> Data {
        try await CLIExecution(r: r, progress: progress, readable: readable, fromMenu: fromMenu).run()
    }
}

struct CLIExecution {
    let r: CLIRequest
    let progress: CLIProgress
    let readable: Bool
    let fromMenu: Bool
    let term = CLITerminal.current
    var interactive: Bool { readable && term.interactive }
    let disk = ScannerService().getDiskInfo()
    func output(_ value: some Encodable, _ text: @autoclosure () -> String) throws -> Data {
        if readable { return Data(text().utf8) }
        return try CleanCLI.encode(value, pretty: true)
    }

    func run() async throws -> Data {
        switch r.name {
        case "help": return try output(["help": r.help], r.helpText(term))
        case "status": return try status()
        case "history": return try history()
        case "show" where r.args[0].allSatisfy(\.isNumber): return try await process()
        case "processes", "stop": return try await processes()
        case "ports": return try await ports()
        case "startup": return try await startup()
        case "apps": return try await apps()
        default: break
        }
        if !AppViewModel.probeFullDiskAccess() {
            CLIEnvironment.retryWithAppPermission()
            throw CleanCLIError.noDiskAccess
        }
        if r.name == "big" { return try await big() }
        if r.name == "uninstall" { return try await uninstall() }
        return try await inventory()
    }
    func status() throws -> Data {
        let last = ScanReport.last()
        let memory = ProcessService().memoryUsage()
        let heavy = try ProcessAudit.samples().max { $0.memoryBytes < $1.memoryBytes }
        let junk = last?.items.filter { $0.tier == .safe }.map(\.bytes).reduce(Int64(0), +)
        let fields: [String: String] = [
            "diskUsed": disk?.usedStr ?? "unknown", "diskFree": disk?.freeStr ?? "unknown",
            "memory": formatBytes(Int64(memory.usedBytes)) + " of "
                + formatBytes(Int64(memory.totalBytes)),
            "toCheckFirst": last?.totals["review"]?.size ?? (last == nil ? "unknown" : "0 B"), "junk": junk.map { formatBytes($0) } ?? "unknown",
            "lastScan": last.map { CLITerminal.date($0.date) } ?? "never",
            "heaviest": heavy.map { $0.name + " " + formatBytes($0.memoryBytes) } ?? "unknown",
            "fullDiskAccess": AppViewModel.probeFullDiskAccess() ? "on" : "off",
        ]
        var lines = term.disk(disk) + [""]
        lines += term.fields([("Memory", fields["memory"]!), ("Most memory", fields["heaviest"]!), ("Full Disk Access", fields["fullDiskAccess"]!)])
        lines.append("")
        if last == nil {
            lines.append("No scan yet. Run mackit scan")
        } else {
            lines += term.fields([("Last scan", fields["lastScan"]!), ("Safe to remove", fields["junk"]!), ("Check first", fields["toCheckFirst"]!)])
        }
        return try output(fields, lines.joined(separator: "\n"))
    }
    func history() throws -> Data {
        let entries = CleanHistory.recent(limit: r.limit ?? Int.max, names: true).map(\.line)
        return try output(
            ["items": entries],
            entries.isEmpty ? "Nothing yet." : term.list("History", entries))
    }
    func process() async throws -> Data {
        guard let pid = pid_t(r.args[0]),
            let item = try await ProcessAudit.report(all: true).items.first(where: { $0.pid == pid }),
            let detail = await PortsService().details(pid: pid)
        else { throw CLIProblem("Process not found.") }
        let ports = await PortsService().list().filter { $0.pid == pid }.map(\.port)
        struct Info: Encodable {
            let process: ProcessReport.Item
            let description: String
            let parent: String
            let ports: [Int]
        }
        let info = Info(
            process: item,
            description: item.folder.map { item.name + " is running in " + $0 } ?? item.command,
            parent: "\(detail.parentName) (\(detail.parentPID))", ports: ports)
        let values = [
            ("What", CLITerminal.shortPath(item.command)), ("Folder", item.folder.map(CLITerminal.shortPath) ?? "Unknown"),
            ("Running for", item.runningFor),
            ("CPU", "\(item.cpuPercent)%"), ("Memory", item.memory), ("Started by", info.parent),
            ("Ports", ports.isEmpty ? "None" : ports.map(String.init).joined(separator: ", ")),
            ("Worth knowing", item.concerns.isEmpty ? "No concerns" : item.concerns.joined(separator: ", ")),
            ("Stop it", item.canStop && !item.concerns.isEmpty ? "mackit stop \(pid)" : "Cannot stop by number"),
        ]
        return try output(info, ([term.paint(term.pair(item.name, String(pid)), "1"), ""] + term.fields(values)).joined(separator: "\n"))
    }
    func inventory() async throws -> Data {
        var inventory = [CleanItem]()
        let scan: ScanReport
        if ["show", "open"].contains(r.name), let last = ScanReport.last(),
            (0..<600).contains(-last.date.timeIntervalSinceNow)
        {
            scan = last
        } else {
            progress.begin("Looking for junk")
            inventory = try await CleanInventory.load(progress: progress)
            scan = ScanReport(items: inventory, diskFree: disk?.freeStr)
            if r.name != "clean" || r.flags.isEmpty && r.args.isEmpty { try scan.save() }
        }
        if r.name == "show" || r.name == "open" {
            let item = try scan.resolve(r.args[0])
            if r.name == "open" {
                try CleanCLI.reveal(item)
                return try output(["path": item.path], CLITerminal.safe(CLITerminal.shortPath(item.location)))
            }
            struct Details: Encodable {
                let item: ScanReport.Item
                let effect: String
                let biggest: [ScanReport.Item.Part]
                let remove: String?
            }
            let command = scan.command(item)
            let details = Details(item: item, effect: item.effect, biggest: item.inside, remove: command)
            return try output(
                details,
                term.details(item, children: details.biggest, command: command).joined(separator: "\n"))
        }
        guard r.name == "scan" || r.name == "clean" else { throw CleanCLIError.usage }
        let rows = try scan.filtered(r)
        if rows.isEmpty && readable && (r.name == "scan" || r.flags.isEmpty && r.args.isEmpty) {
            return Data("No items found. Try mackit scan --all.".utf8)
        }
        if r.name == "scan" {
            let report = ScanReport(rows: Array(rows.prefix(r.limit ?? Int.max)), diskFree: scan.diskFree)
            return try output(
                report, term.scan(report, limit: r["all"] != nil || r.limit != nil ? Int.max : 5))
        }
        return try clean(inventory, scan, rows)
    }
    func clean(_ inventory: [CleanItem], _ scan: ScanReport, _ rows: [ScanReport.Item]) throws -> Data {
        let names = Dictionary(scan.items.map { ($0.path, $0.name) }, uniquingKeysWith: { a, _ in a })
        if r.flags.isEmpty && r.args.isEmpty {
            progress.finish()
            guard term.interactive else { return Data(term.scan(scan).utf8) }
            let picker = CLIPicker(
                "Pick what to remove",
                rows.map {
                    .init(
                        name: $0.name, path: $0.location, reason: $0.reason, bytes: $0.bytes, tier: $0.tier,
                        type: $0.type)
                }, header: disk.map { $0.freeStr + " free of " + $0.totalStr } ?? "")
            let ids = try CLITerminal.pick(
                picker,
                details: { i in
                    CLITerminal.current.details(rows[i], children: rows[i].inside, command: scan.command(rows[i]))
                }, open: { try CleanCLI.reveal(rows[$0]) })
            if ids.isEmpty { return Data() }
            let result = CleanCLI.remove(ids.map { inventory[$0] }, confirmed: true, progress: progress, names: names)
            return Data(term.results(result, before: disk?.freeStr).utf8)
        }
        let chosen: [CleanItem]
        if !r.args.isEmpty {
            let paths = try r.args.map { try scan.resolve($0).path }
            chosen = try CleanAgent.choose(.paths(paths), from: inventory)
        } else {
            let tier: CleanTier = r["safe"] != nil ? .safe : .system
            let paths = Set(rows.map(\.path))
            chosen = inventory.filter { $0.verdict.tier == tier && paths.contains($0.artifact.path) }
        }
        if r.yes, !r.args.isEmpty, let previous = ScanReport.last(),
            (0..<600).contains(-previous.date.timeIntervalSinceNow)
        {
            for key in r.args {
                do {
                    let old = try previous.resolve(key)
                    let current = try scan.resolve(key)
                    if old.path != current.path || old.tier != current.tier {
                        throw CLIProblem("This item changed. Scan again before removing it. " + current.reason)
                    }
                } catch CleanCLIError.notInScan { continue }
            }
        }
        let report = CleanCLI.remove(chosen, confirmed: r.yes, progress: progress, names: names)
        if r.yes { return try output(report, term.results(report, before: disk?.freeStr)) }
        return try output(report, term.preview(report, command: r.confirmation))
    }

}

extension CleanCLI {
    static func reveal(_ item: ScanReport.Item) throws {
        let paths = item.members.isEmpty ? [item.path] : item.members.map(\.path)
        guard paths.allSatisfy({ $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) })
        else { throw CLIProblem("No file to show in Finder.") }
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }

    static func remove(_ items: [CleanItem], confirmed: Bool, progress: CLIProgress, names: [String: String]) -> CleanReport {
        if !confirmed { return CleanAgent().clean(items, isConfirmed: false, names: names) }
        progress.begin("Checking selected items")
        let (ready, skipped) = CleanInventory.recheck(items)
        let result = CleanAgent().clean(ready, isConfirmed: true, progress: progress, names: names)
        let report = CleanReport(
            date: result.date, isDryRun: false, deleted: result.deleted,
            movedToTrash: result.movedToTrash,
            failed: skipped + result.failed, freed: result.freed, diskFree: result.diskFree)
        record(report)
        return report
    }
}

extension ScanReport {
    func command(_ item: Item) -> String? {
        guard item.tier != .manual else { return nil }
        let key = (try? resolve(item.id)) != nil ? item.id : CleanerService.shellQuote(item.path)
        return "mackit clean " + key + " --yes"
    }
}

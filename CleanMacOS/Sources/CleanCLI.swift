import AppKit
import Foundation

enum CleanSelection: Equatable {
    case safe
    case system
    case paths([String])
}

enum CleanCommand: Equatable {
    case scan
    case processes
    case stop([pid_t], isConfirmed: Bool)
    case clean(CleanSelection, isConfirmed: Bool)

    static func parse(_ arguments: [String]) throws -> CleanCommand {
        guard let name = arguments.first else { throw CleanCLIError.usage }
        var rest = Array(arguments.dropFirst())
        if name == "scan", rest.isEmpty { return .scan }
        if name == "processes", rest.isEmpty { return .processes }
        if name == "stop" { return try parseStop(rest) }
        guard name == "clean" else { throw CleanCLIError.usage }
        var tiers: [CleanSelection] = [], isConfirmed = false, paths: [String] = []
        while !rest.isEmpty {
            switch rest.removeFirst() {
            case "--safe": tiers.append(.safe)
            case "--system": tiers.append(.system)
            case "--yes": isConfirmed = true
            case "--path" where !rest.isEmpty: paths.append(rest.removeFirst())
            default: throw CleanCLIError.usage
            }
        }
        if !paths.isEmpty { tiers.append(.paths(paths)) }
        guard tiers.count == 1 else { throw CleanCLIError.usage }
        return .clean(tiers[0], isConfirmed: isConfirmed)
    }

    private static func parseStop(_ arguments: [String]) throws -> CleanCommand {
        var rest = arguments, isConfirmed = false, pids: [pid_t] = []
        while !rest.isEmpty {
            switch rest.removeFirst() {
            case "--yes": isConfirmed = true
            case "--pid" where !rest.isEmpty:
                guard let pid = pid_t(rest.removeFirst()), pid > 1 else { throw CleanCLIError.usage }
                pids.append(pid)
            default: throw CleanCLIError.usage
            }
        }
        guard !pids.isEmpty else { throw CleanCLIError.usage }
        return .stop(pids, isConfirmed: isConfirmed)
    }
}

enum CleanCLIError: LocalizedError, Equatable {
    case usage
    case sandbox, processList
    case noDiskAccess
    case notInScan([String])
    case manualOnly([String])
    case notStoppable([pid_t])

    var errorDescription: String? {
        switch self {
        case .usage: """
            Usage:
              mackit scan
              mackit clean --safe | --system | --path <path> [--path <path>] [--yes]
              mackit processes
              mackit stop --pid <pid> [--pid <pid>] [--yes]
            """
        case .sandbox: "This command runs inside a sandbox, so MacKit cannot see the whole Mac. Run the same command again outside the sandbox."
        case .processList: "MacKit could not read the list of running processes. Try again outside the sandbox."
        case .noDiskAccess: "MacKit needs Full Disk Access. Open System Settings, Privacy & Security, Full Disk Access, turn on MacKit, then try again."
        case .notInScan(let paths): "Not in the current scan, nothing was deleted: \(paths.joined(separator: ", "))"
        case .manualOnly(let paths): "Only a person can clean these in MacKit, nothing was deleted: \(paths.joined(separator: ", "))"
        case .notStoppable(let pids):
            "Not listed by mackit processes or not allowed to stop, nothing was stopped: \(pids.map(String.init).joined(separator: ", "))"
        }
    }
}

struct CleanItem {
    let artifact: Artifact
    let verdict: CleanVerdict
    var members: [Artifact] = []

    var targets: [Artifact] { members.isEmpty ? [artifact] : members }
}

struct ScanReport: Encodable {
    struct Item: Encodable {
        let path, name, size, reason, description: String
        let bytes: Int64
        let tier: CleanTier
        let command: String?
    }
    struct Total: Encodable {
        let count: Int
        let size: String
    }

    let diskFree: String?
    let totals: [String: Total]
    let items: [Item]

    init(items: [CleanItem], diskFree: String?) {
        self.diskFree = diskFree
        totals = Dictionary(grouping: items, by: \.verdict.tier.rawValue).mapValues { group in
            Total(count: group.count, size: formatBytes(group.reduce(0) { $0 + $1.artifact.size }))
        }
        self.items = items.map {
            Item(path: $0.artifact.path, name: $0.artifact.name, size: $0.artifact.sizeHuman, reason: $0.verdict.reason,
                 description: $0.artifact.description, bytes: $0.artifact.size, tier: $0.verdict.tier,
                 command: $0.artifact.reclaim.commandString)
        }
    }
}

struct CleanReport: Codable {
    struct Entry: Codable {
        let path, size: String
        let error: String?
        var name: String?
    }

    let date: Date
    let isDryRun: Bool
    let deleted, movedToTrash, failed: [Entry]
    let freed, diskFree: String?
}

struct CleanAgent {
    static let minBytes: Int64 = 10 * 1_048_576
    var cleaner = CleanerService()

    static func choose(_ selection: CleanSelection, from items: [CleanItem]) throws -> [CleanItem] {
        guard case .paths(let paths) = selection else {
            return items.filter { $0.verdict.tier == (selection == .safe ? .safe : .system) }
        }
        let missing = paths.filter { path in !items.contains { $0.artifact.path == path } }
        guard missing.isEmpty else { throw CleanCLIError.notInScan(missing) }
        let chosen = items.filter { paths.contains($0.artifact.path) }
        let manual = chosen.filter { $0.verdict.tier == .manual }.map(\.artifact.path)
        guard manual.isEmpty else { throw CleanCLIError.manualOnly(manual) }
        return chosen
    }

    func clean(_ items: [CleanItem], isConfirmed: Bool, now: Date = .now, progress: CLIProgress? = nil) -> CleanReport {
        let targets = { (tier: CleanTier) in items.filter { $0.verdict.tier == tier }.flatMap(\.targets) }
        guard isConfirmed else {
            let entries = { (tiers: [CleanTier]) in
                items.filter { tiers.contains($0.verdict.tier) }.map {
                    CleanReport.Entry(path: $0.artifact.path, size: $0.artifact.sizeHuman, error: nil, name: $0.artifact.isGroup ? $0.artifact.name : nil)
                }
            }
            return CleanReport(date: now, isDryRun: true, deleted: entries([.safe, .system]), movedToTrash: entries([.review]), failed: [],
                               freed: nil, diskFree: ScannerService().getDiskInfo()?.freeStr)
        }
        let system = targets(.system), safe = targets(.safe)
        let review = targets(.review).flatMap { item in
            (item.versionLink.map { [$0] } ?? []) + [item.path]
        }
        progress?.begin("Removing items", total: safe.count + system.count + review.count)
        let removals = [cleaner.reclaim(safe, progress: progress)] + (system.isEmpty ? [] : [cleaner.deletePrivileged(system)])
        for _ in system { progress?.advance() }
        let trashed = cleaner.moveToTrash(review, progress: progress).deleted
        let deleted = removals.flatMap(\.deleted)
        let entry = { (result: DeleteResult) in CleanReport.Entry(path: result.path, size: formatBytes(result.size), error: result.error) }
        return CleanReport(date: now, isDryRun: false, deleted: deleted.filter(\.success).map(entry),
                           movedToTrash: trashed.filter(\.success).map(entry),
                           failed: (deleted + trashed).filter { !$0.success }.map(entry),
                           freed: formatBytes(removals.reduce(0) { $0 + $1.totalFreed }), diskFree: ScannerService().getDiskInfo()?.freeStr)
    }
}

enum CleanCLI {
    static let flag = "--cli"

    static func run(_ arguments: [String]) -> Never {
        if arguments.isEmpty || arguments == ["--help"] {
            print(CommandOutput.help)
            exit(0)
        }
        let readable = CommandOutput.readable(terminal: isatty(STDOUT_FILENO) == 1, term: ProcessInfo.processInfo.environment["TERM"],
                                              json: arguments.contains("--json"))
        let progress = CLIProgress()
        Task.detached {
            do {
                let output = try await perform(CleanCommand.parse(arguments.filter { $0 != "--json" }), progress: progress, readable: readable)
                progress.finish()
                FileHandle.standardOutput.write(output + Data("\n".utf8))
                exit(0)
            } catch {
                progress.finish()
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(2)
            }
        }
        dispatchMain()
    }

    static func perform(_ command: CleanCommand, progress: CLIProgress, readable: Bool, sandboxed: Bool = CLIEnvironment.sandboxed, useFile: URL = CleanHistory.useFile) async throws -> Data {
        func output<T: Encodable>(_ report: T, _ text: (T) -> String) throws -> Data {
            if readable { return Data(text(report).utf8) }
            return try encode(report, pretty: true)
        }
        guard !sandboxed else { throw CleanCLIError.sandbox }
        switch command {
        case .scan, .clean:
            if !AppViewModel.probeFullDiskAccess() {
                CLIEnvironment.retryWithAppPermission()
                throw CleanCLIError.noDiskAccess
            }
            progress.begin("Looking for junk")
        case .processes, .stop:
            progress.begin("Checking processes")
        }
        CleanHistory.recordUse(to: useFile)
        switch command {
        case .scan:
            return try output(ScanReport(items: try await CleanInventory.load(progress: progress), diskFree: ScannerService().getDiskInfo()?.freeStr), CommandOutput.scan)
        case .clean(let selection, let isConfirmed):
            let report = CleanAgent().clean(try CleanAgent.choose(selection, from: await CleanInventory.load(progress: progress)), isConfirmed: isConfirmed, progress: progress)
            progress.finish()
            if isConfirmed { record(report) }
            return try output(report, CommandOutput.clean)
        case .processes:
            return try output(await ProcessAudit.report(), CommandOutput.processes)
        case .stop(let pids, let isConfirmed):
            let report = try await ProcessAudit.stop(pids, isConfirmed: isConfirmed, progress: progress)
            progress.finish()
            if isConfirmed { record(report) }
            return try output(report, CommandOutput.stop)
        }
    }

    private static func record(_ report: some Encodable) {
        do {
            try CleanHistory.append(encode(report, pretty: false))
        } catch {
            FileHandle.standardError.write(Data("Could not save the history: \(error.localizedDescription)\n".utf8))
        }
    }

    static func encode(_ value: some Encodable, pretty: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

enum CleanHistory {
    static let defaultFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CleanMacOS/clean-history.jsonl")

    static let useFile = defaultFile.deletingLastPathComponent().appendingPathComponent("last-use")

    static func recordUse(to file: URL = useFile) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(Date.now.ISO8601Format().utf8).write(to: file, options: .atomic)
        } catch {}
    }

    static func wasUsed(file: URL = useFile, recent: [String]) -> Bool {
        !recent.isEmpty || FileManager.default.fileExists(atPath: file.path)
    }

    static func recent(from file: URL = defaultFile) -> [String] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let date = DateFormatter()
        date.doesRelativeDateFormatting = true
        date.dateStyle = .medium
        date.timeStyle = .short
        var rows: [String] = []
        for line in data.split(separator: 10).reversed() {
            let when: Date, detail: String, failures: Int
            if let clean = try? decoder.decode(CleanReport.self, from: line), !clean.isDryRun {
                let count = clean.deleted.count + clean.movedToTrash.count
                when = clean.date
                detail = "freed \(clean.freed ?? "0 B"), \(count) \(count == 1 ? "item" : "items")"
                failures = clean.failed.count
            } else if let stop = try? decoder.decode(StopReport.self, from: line), !stop.isDryRun {
                let count = stop.stopped.count
                when = stop.date
                detail = "Stopped \(count) \(count == 1 ? "process" : "processes")"
                failures = stop.failed.count
            } else { continue }
            rows.append("\(date.string(from: when)), \(detail)" + (failures > 0 ? ", \(failures) failed" : ""))
            if rows.count == 5 { break }
        }
        return rows
    }

    static func append(_ line: Data, to file: URL = defaultFile) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line + Data("\n".utf8))
    }
}

enum CommandOutput {
    static let help = """
        mackit scan          See what takes up space and what is safe to remove.
        mackit clean --safe  Preview cleanup. Add --yes to remove the listed items.
        mackit processes     Find apps and tasks using power or memory.
        mackit stop --pid N  Preview stopping a task. Add --yes to stop it.

        Use --json for machine-readable output.
        """

    static func readable(terminal: Bool, term: String?, json: Bool) -> Bool {
        terminal && term != "dumb" && !json
    }

    private static func column(_ size: String) -> String {
        size.padding(toLength: 10, withPad: " ", startingAt: 0)
    }

    static func scan(_ report: ScanReport) -> String {
        let names = [("safe", "Safe to remove"), ("review", "Check first"), ("system", "Needs an administrator"), ("manual", "Keep or review in MacKit")]
        var lines = names.map { key, label in
            let total = report.totals[key]
            return "\(label): \(total?.size ?? "0 B") (\(total?.count ?? 0) items)"
        }
        lines.append("")
        lines += report.items.prefix(10).map { "\(column($0.size)) \($0.name)  \($0.reason)" }
        lines.append("\nPreview safe cleanup with mackit clean --safe")
        return lines.joined(separator: "\n")
    }

    static func clean(_ report: CleanReport) -> String {
        let count = report.deleted.count + report.movedToTrash.count
        let summary = report.isDryRun ? "Preview: \(count) items. Nothing was removed." :
            "Freed \(report.freed ?? "0 B"). Moved \(report.movedToTrash.count) items to the Trash."
        let items = (report.deleted + report.movedToTrash).prefix(10).map { "\(column($0.size)) \($0.name ?? $0.path)" }
        let failures = report.failed.map { "Failed: \($0.path)  \($0.error ?? "Could not remove item")" }
        let next = report.isDryRun ? "To confirm, repeat this command with --yes" : "Check remaining space with mackit scan"
        return ([summary] + items + failures + [next]).joined(separator: "\n")
    }

    static func processes(_ report: ProcessReport) -> String {
        let items = report.items.prefix(10).map { "\($0.pid)  \($0.name)  \($0.memory)  \($0.concerns.joined(separator: ", "))" }
        let next = report.items.contains(where: \.canStop) ? "Preview stopping a task with mackit stop --pid N, replacing N with its number." :
            "Check again with mackit processes"
        return (["Memory in use: \(report.memory.used) of \(report.memory.total). \(report.items.count) tasks worth checking."] + items + [next]).joined(separator: "\n")
    }

    static func stop(_ report: StopReport) -> String {
        let summary = report.isDryRun ? "Preview: \(report.stopped.count) tasks. Nothing was stopped." : "Stopped \(report.stopped.count) tasks."
        let items = report.stopped.prefix(10).map { "\($0.pid)  \($0.name)" }
        let failures = report.failed.map { "Failed: \($0.pid)  \($0.name)  \($0.error ?? "Still running")" }
        let next = report.isDryRun ? "To confirm, repeat this command with --yes" : "Check again with mackit processes"
        return ([summary] + items + failures + [next]).joined(separator: "\n")
    }
}

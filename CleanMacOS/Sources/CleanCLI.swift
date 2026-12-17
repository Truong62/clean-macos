import AppKit
import Foundation

enum CleanSelection: Equatable {
    case safe
    case system
    case paths([String])
}

enum CleanCommand: Equatable {
    case request(CLIRequest)
    case scan
    case processes
    case stop([pid_t], isConfirmed: Bool)
    case clean(CleanSelection, isConfirmed: Bool)

    static func parse(_ arguments: [String]) throws -> CleanCommand {
        guard !arguments.isEmpty, let request = try? CLIRequest(arguments) else { throw CleanCLIError.usage }
        switch request.name {
        case "scan" where arguments.count == 1: return .scan
        case "processes" where arguments.count == 1: return .processes
        case "stop" where request["port"] == nil: return .stop(request.args.compactMap { pid_t($0) }, isConfirmed: request.yes)
        case "clean" where request["except"] == nil && request["min"] == nil && request["type"] == nil:
            let selection: CleanSelection = request["safe"] != nil ? .safe : request["system"] != nil ? .system : .paths(request.args)
            return .clean(selection, isConfirmed: request.yes)
        default: return .request(request)
        }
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

struct ScanReport: Codable {
    struct Item: Codable {
        let id, original, type, owner: String
        let changed: Date?
        let members: [Part]
        var name: String
        let path, size, reason, description: String
        let bytes: Int64
        let tier: CleanTier
        let command: String?
    }
    struct Total: Codable {
        let count: Int
        let size: String
    }

    let diskFree: String?
    var date = Date()
    let totals: [String: Total]
    let items: [Item]

    init(items: [CleanItem], diskFree: String?) {
        var rows = items.map(Item.init)
        let counts = Dictionary(grouping: rows, by: \.name)
        for i in rows.indices where (counts[rows[i].name]?.count ?? 0) > 1 {
            let parent = CLITerminal.shortPath((rows[i].path as NSString).deletingLastPathComponent)
            rows[i].name = rows[i].original + " in " + (parent.hasPrefix("~/") ? String(parent.dropFirst(2)) : parent)
        }
        self.init(rows: rows, diskFree: diskFree)
    }

    init(rows: [Item], diskFree: String?) {
        self.diskFree = diskFree
        items = rows
        totals = Dictionary(grouping: rows, by: \.tier.rawValue).mapValues { group in
            Total(count: group.count, size: formatBytes(group.reduce(0) { $0 + $1.bytes }))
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

    func clean(_ items: [CleanItem], isConfirmed: Bool, now: Date = .now, progress: CLIProgress? = nil, names: [String:String] = [:]) -> CleanReport {
        let targets = { (tier: CleanTier) in items.filter { $0.verdict.tier == tier }.flatMap(\.targets) }
        guard isConfirmed else {
            let entries = { (tiers: [CleanTier]) in
                items.filter { tiers.contains($0.verdict.tier) }.map {
                    CleanReport.Entry(path: $0.artifact.path, size: $0.artifact.sizeHuman, error: nil, name: names[$0.artifact.path] ?? $0.artifact.name)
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
        let entry = { (result: DeleteResult) in CleanReport.Entry(path: result.path, size: formatBytes(result.size), error: result.error, name: names[result.path] ?? result.name) }
        return CleanReport(date: now, isDryRun: false, deleted: deleted.filter(\.success).map(entry),
                           movedToTrash: trashed.filter(\.success).map(entry),
                           failed: (deleted + trashed).filter { !$0.success }.map(entry),
                           freed: formatBytes(removals.reduce(0) { $0 + $1.totalFreed }), diskFree: ScannerService().getDiskInfo()?.freeStr)
    }
}

enum CleanCLI {
    static let flag = "--cli"

    static func run(_ arguments: [String]) -> Never {
        let readable = isatty(1) == 1 && !arguments.contains("--json")
        let progress = CLIProgress(terminal: readable && isatty(2) == 1)
        Task.detached {
            do {
                let input = arguments.filter { $0 != "--json" }
                let output: Data
                if input.isEmpty && readable && CLITerminal.current.interactive {
                    output = try await menu(progress)
                } else {
                    let request = try CLIRequest(input, interactive: readable)
                    output = try await perform(.request(request), progress: progress, readable: readable)
                }
                progress.finish()
                FileHandle.standardOutput.write(output + Data("\n".utf8))
                exit(0)
            } catch {
                progress.finish()
                FileHandle.standardError.write(Data((error.localizedDescription.components(separatedBy: "\n").map(CLITerminal.safe).joined(separator: "\n") + "\n").utf8))
                exit(2)
            }
        }
        dispatchMain()
    }

    static func perform(_ command: CleanCommand, progress: CLIProgress, readable: Bool, sandboxed: Bool = CLIEnvironment.sandboxed, useFile: URL = CleanHistory.useFile) async throws -> Data {
        if case .request(let request) = command, request.name == "help" {
            return try await execute(request, progress: progress, readable: readable)
        }
        guard !sandboxed else { throw CleanCLIError.sandbox }
        var args: [String]
        switch command {
        case .request(let request): let output = try await execute(request, progress: progress, readable: readable)
            CleanHistory.recordUse(to: useFile)
            return output
        case .scan: args = ["scan"]
        case .processes: args = ["processes"]
        case .stop(let pids, let yes): args = ["stop"] + pids.map(String.init) + (yes ? ["--yes"] : [])
        case .clean(let selection, let yes):
            args = ["clean"]
            switch selection {
            case .safe: args.append("--safe")
            case .system: args.append("--system")
            case .paths(let paths): args += paths
            }
            if yes { args.append("--yes") }
        }
        return try await perform(.request(CLIRequest(args)), progress: progress, readable: readable, sandboxed: sandboxed, useFile: useFile)
    }

    static func record(_ report: some Encodable) {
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

    static func recent(from file: URL = defaultFile, limit: Int = 5, names: Bool = false) -> [String] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let date = DateFormatter()
        date.doesRelativeDateFormatting = true
        date.dateStyle = .medium
        date.timeStyle = .short
        var rows: [String] = []
        for line in data.split(separator: 10).reversed() {
            let when: Date, failures: Int
            var detail: String
            if let clean = try? decoder.decode(CleanReport.self, from: line), !clean.isDryRun {
                let count = clean.deleted.count + clean.movedToTrash.count
                when = clean.date
                detail = "freed \(clean.freed ?? "0 B"), \(count) \(count == 1 ? "item" : "items")"
                failures = clean.failed.count
                if names { detail += "  " + (clean.deleted + clean.movedToTrash + clean.failed).map { $0.name ?? $0.path }.joined(separator: ", ") }
            } else if let stop = try? decoder.decode(StopReport.self, from: line), !stop.isDryRun {
                let count = stop.stopped.count
                when = stop.date
                detail = "Stopped \(count) \(count == 1 ? "process" : "processes")"
                failures = stop.failed.count
                if names { detail += "  " + (stop.stopped + stop.failed).map(\.name).joined(separator: ", ") }
            } else { continue }
            rows.append("\(date.string(from: when)), \(detail)" + (failures > 0 ? ", \(failures) failed" : ""))
            if rows.count == limit { break }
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
        CLITerminal.current.scan(report)
    }

    static func clean(_ report: CleanReport) -> String {
        let count = report.deleted.count + report.movedToTrash.count
        let summary = report.isDryRun ? "Preview: \(count) items. Nothing was removed." :
            "Freed \(report.freed ?? "0 B"). Moved \(report.movedToTrash.count) items to the Trash."
        let items = report.deleted.map { "Delete  \(column($0.size)) \(CLITerminal.safe($0.name ?? $0.path))" }
            + report.movedToTrash.map { "Trash   \(column($0.size)) \(CLITerminal.safe($0.name ?? $0.path))" }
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
        let items = report.stopped.map { "\($0.pid)  \($0.name)" }
        let failures = report.failed.map { "Failed: \($0.pid)  \($0.name)  \($0.error ?? "Still running")" }
        let next = report.isDryRun ? "To confirm, repeat this command with --yes" : "Check again with mackit processes"
        return ([summary] + items + failures + [next]).joined(separator: "\n")
    }
}

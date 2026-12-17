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
        case .noDiskAccess: "Turn on Full Disk Access for the terminal app running this command, then restart that app."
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

struct CleanReport: Encodable {
    struct Entry: Encodable {
        let path, size: String
        let error: String?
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

    func clean(_ items: [CleanItem], isConfirmed: Bool, now: Date = .now) -> CleanReport {
        let targets = { (tier: CleanTier) in items.filter { $0.verdict.tier == tier }.flatMap(\.targets) }
        guard isConfirmed else {
            let entries = { (tiers: [CleanTier]) in
                items.filter { tiers.contains($0.verdict.tier) }.map {
                    CleanReport.Entry(path: $0.artifact.path, size: $0.artifact.sizeHuman, error: nil)
                }
            }
            return CleanReport(date: now, isDryRun: true, deleted: entries([.safe, .system]), movedToTrash: entries([.review]), failed: [],
                               freed: nil, diskFree: ScannerService().getDiskInfo()?.freeStr)
        }
        let system = targets(.system)
        let removals = [cleaner.reclaim(targets(.safe))] + (system.isEmpty ? [] : [cleaner.deletePrivileged(system)])
        let trashed = cleaner.moveToTrash(targets(.review).map(\.path)).deleted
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
        Task.detached {
            do {
                let output = try await perform(CleanCommand.parse(arguments))
                FileHandle.standardOutput.write(output + Data("\n".utf8))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(2)
            }
        }
        dispatchMain()
    }

    static func perform(_ command: CleanCommand) async throws -> Data {
        switch command {
        case .scan:
            return try encode(ScanReport(items: try await CleanInventory.load(), diskFree: ScannerService().getDiskInfo()?.freeStr), pretty: true)
        case .clean(let selection, let isConfirmed):
            let report = CleanAgent().clean(try CleanAgent.choose(selection, from: await CleanInventory.load()), isConfirmed: isConfirmed)
            if isConfirmed { record(report) }
            return try encode(report, pretty: true)
        case .processes:
            return try encode(await ProcessAudit.report(), pretty: true)
        case .stop(let pids, let isConfirmed):
            let report = try await ProcessAudit.stop(pids, isConfirmed: isConfirmed)
            if isConfirmed { record(report) }
            return try encode(report, pretty: true)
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

    static func append(_ line: Data, to file: URL = defaultFile) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line + Data("\n".utf8))
    }
}

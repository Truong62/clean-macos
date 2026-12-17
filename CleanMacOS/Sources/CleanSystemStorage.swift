import Foundation
import Darwin

struct CleanSystemItem: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case snapshot, simulator, runtime, metal }
    let kind: Kind
    let identifier: String
    let name: String
    let detail: String
    var id: String { kind.rawValue + ":" + identifier }
}

struct CleanStorageCommandRunner: CommandRunning {
    var timeout: TimeInterval = 120

    func run(_ path: String, _ arguments: [String]) -> CommandResult {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mackit-command-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let out = root.appendingPathComponent("out")
            let err = root.appendingPathComponent("err")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            FileManager.default.createFile(atPath: err.path, contents: nil)
            let stdout = try FileHandle(forWritingTo: out)
            let stderr = try FileHandle(forWritingTo: err)
            defer { try? stdout.close(); try? stderr.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = stdout
            process.standardError = stderr
            process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            let deadline = Date().addingTimeInterval(timeout)
            while done.wait(timeout: .now() + 0.1) == .timedOut {
                if Date() >= deadline || Task.isCancelled {
                    process.terminate()
                    if done.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
                    return CommandResult(status: -1, output: "", error: "The command was cancelled or timed out; rescan before retrying.")
                }
            }
            let output = String(decoding: try Data(contentsOf: out), as: UTF8.self)
            let error = String(decoding: try Data(contentsOf: err), as: UTF8.self)
            return CommandResult(status: process.terminationStatus, output: output, error: error)
        } catch {
            return CommandResult(status: -1, output: "", error: error.localizedDescription)
        }
    }
}

struct CleanSystemStorage: Sendable {
    var runner: any CommandRunning = CleanStorageCommandRunner()
    var onlyMetalAsset: @Sendable (String) throws -> Bool = { try Self.isSingleMetalAsset($0) }
    var metalAssetExists: @Sendable (String) -> Bool = { path in
        guard let asset = Self.metalAsset(path) else { return true }
        return FileManager.default.fileExists(atPath: asset.path)
    }

    func scan() -> [CleanSystemItem] {
        var items: [CleanSystemItem] = []
        for kind in [CleanSystemItem.Kind.snapshot, .simulator, .runtime, .metal] {
            if Task.isCancelled { break }
            items += (try? list(kind)) ?? []
        }
        return items
    }

    func snapshots() throws -> [CleanSystemItem] { try list(.snapshot) }

    func remove(_ item: CleanSystemItem) throws {
        try Task.checkCancellation()
        switch item.kind {
        case .snapshot:
            guard UUID(uuidString: item.identifier) != nil else { throw failure("Invalid snapshot UUID.") }
            let phase = try command("/usr/bin/tmutil", ["currentphase"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard phase == "BackupNotRunning" else {
                throw failure("A backup is running, or its state cannot be verified.")
            }
        case .simulator, .runtime:
            guard UUID(uuidString: item.identifier) != nil else { throw failure("Invalid simulator identifier.") }
        case .metal:
            guard item.identifier == "metalToolchain" else { throw failure("Unsupported Xcode component.") }
            try ensureXcodeIdle()
        }
        guard let current = try list(item.kind).first(where: { $0.id == item.id }),
              current.name == item.name, current.detail == item.detail else {
            throw failure("The item changed or is no longer eligible. Scan again.")
        }
        if item.kind == .runtime {
            let devices = try deviceEntries()
            guard devices.allSatisfy({ $0.state == "Shutdown" }) else {
                throw failure("A simulator is active or its state is unknown.")
            }
            try ensureXcodeIdle()
        }
        try Task.checkCancellation()
        switch item.kind {
        case .snapshot: _ = try command("/usr/sbin/diskutil", ["apfs", "deleteSnapshot", "/System/Volumes/Data", "-uuid", item.identifier, "-wait"])
        case .simulator: _ = try command("/usr/bin/xcrun", ["simctl", "delete", item.identifier])
        case .runtime: _ = try command("/usr/bin/xcrun", ["simctl", "runtime", "delete", item.identifier])
        case .metal: _ = try command("/usr/bin/xcodebuild", ["-deleteComponent", "metalToolchain"])
        }
        guard try !listedIdentifiers(item.kind).contains(item.identifier) else {
            throw failure("The system still lists this item. Removal has not been confirmed; rescan before retrying.")
        }
        if item.kind == .metal {
            let components = item.detail.components(separatedBy: " | ")
            guard components.count == 2, !metalAssetExists(components[1]) else {
                throw failure("The Metal download is still on disk. Removal has not been confirmed.")
            }
        }
    }

    private func command(_ executable: String, _ arguments: [String]) throws -> String {
        try Task.checkCancellation()
        let result = runner.run(executable, arguments)
        guard result.status == 0 else {
            throw failure(result.error.isEmpty ? "The system command failed. No success was recorded." : result.error)
        }
        return result.output
    }

    private func list(_ kind: CleanSystemItem.Kind) throws -> [CleanSystemItem] {
        switch kind {
        case .snapshot:
            let entries = try snapshotEntries()
            let mounts = try command("/sbin/mount", [])
            guard !mounts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw failure("Cannot verify mounted snapshots.") }
            let newest = entries.compactMap { ($0["SnapshotXID"] as? NSNumber)?.int64Value }.max()
            return entries.compactMap { entry in
                guard let name = entry["SnapshotName"] as? String,
                      name.range(of: #"^com\.apple\.TimeMachine\.\d{4}-\d{2}-\d{2}-\d{6}\.local$"#, options: .regularExpression) != nil,
                      let uuid = entry["SnapshotUUID"] as? String, UUID(uuidString: uuid) != nil,
                      let xid = (entry["SnapshotXID"] as? NSNumber)?.int64Value, xid != newest,
                      entry["Purgeable"] as? Bool == true,
                      !mounts.split(separator: "\n").contains(where: { $0.hasPrefix(name + "@") }) else { return nil }
                return CleanSystemItem(kind: .snapshot, identifier: uuid, name: name, detail: "XID \(xid) on startup Data volume")
            }
        case .simulator:
            return try deviceEntries().filter { $0.state == "Shutdown" }.map {
                CleanSystemItem(kind: .simulator, identifier: $0.id, name: $0.name, detail: $0.runtime)
            }
        case .runtime:
            return try runtimeEntries().compactMap { id, item in
                guard item["deletable"] as? Bool == true,
                      let kind = item["kind"] as? String, kind.hasPrefix("Patchable"),
                      let runtime = item["runtimeIdentifier"] as? String,
                      let build = item["build"] as? String,
                      let state = item["state"] as? String, ["Ready", "Unmounted"].contains(state),
                      UUID(uuidString: id) != nil else { return nil }
                return CleanSystemItem(kind: .runtime, identifier: id, name: runtime, detail: build)
            }.sorted { $0.id < $1.id }
        case .metal:
            let state = try metalState()
            guard state["status"]?.lowercased() == "installed", let path = state["assetPath"],
                  let build = state["buildVersion"], !build.isEmpty,
                  try onlyMetalAsset(path) else { return [] }
            return [CleanSystemItem(kind: .metal, identifier: "metalToolchain", name: "Metal Toolchain", detail: build + " | " + path)]
        }
    }

    private func listedIdentifiers(_ kind: CleanSystemItem.Kind) throws -> Set<String> {
        switch kind {
        case .snapshot: return Set(try snapshotEntries().compactMap { $0["SnapshotUUID"] as? String })
        case .simulator: return Set(try deviceEntries().map(\.id))
        case .runtime: return Set(try runtimeEntries().keys)
        case .metal:
            let state = try metalState()
            guard let status = state["status"]?.lowercased(), ["installed", "not installed", "notinstalled", "not_installed"].contains(status) else {
                throw failure("Unrecognized Xcode component status.")
            }
            return status == "installed" ? ["metalToolchain"] : []
        }
    }

    private func snapshotEntries() throws -> [[String: Any]] {
        let output = try command("/usr/sbin/diskutil", ["apfs", "listSnapshots", "-plist", "/System/Volumes/Data"])
        guard let object = try PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil) as? [String: Any],
              let entries = object["Snapshots"] as? [[String: Any]],
              entries.allSatisfy({ ($0["SnapshotUUID"] as? String).flatMap(UUID.init(uuidString:)) != nil && $0["SnapshotXID"] is NSNumber }) else {
            throw failure("Cannot verify the snapshot inventory.")
        }
        return entries
    }

    private struct Device {
        let id: String
        let name: String
        let state: String
        let runtime: String
    }

    private func deviceEntries() throws -> [Device] {
        let json = try object(command("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"]))
        guard let runtimes = json["devices"] as? [String: [[String: Any]]] else { throw failure("Cannot parse simulator state.") }
        var devices: [Device] = []
        for (runtime, entries) in runtimes {
            for entry in entries {
                guard let id = entry["udid"] as? String, UUID(uuidString: id) != nil,
                      let name = entry["name"] as? String, let state = entry["state"] as? String else {
                    throw failure("Incomplete simulator state.")
                }
                devices.append(Device(id: id, name: name, state: state, runtime: runtime))
            }
        }
        return devices
    }

    private func runtimeEntries() throws -> [String: [String: Any]] {
        let json = try object(command("/usr/bin/xcrun", ["simctl", "runtime", "list", "--json"]))
        guard let entries = json as? [String: [String: Any]] else { throw failure("Cannot parse runtime state.") }
        return entries
    }

    private func metalState() throws -> [String: String] {
        let json = try object(command("/usr/bin/xcodebuild", ["-showComponent", "metalToolchain", "-json"]))
        guard let status = json["status"] as? String else { throw failure("Cannot parse Xcode component state.") }
        var values = json.compactMapValues { $0 as? String }
        values["status"] = status
        return values
    }

    private static func metalAsset(_ path: String) -> URL? {
        let base = URL(fileURLWithPath: "/System/Library/AssetsV2/com_apple_MobileAsset_MetalToolchain", isDirectory: true)
        var asset = URL(fileURLWithPath: path).standardizedFileURL
        while asset.pathExtension != "asset", asset.path != "/" { asset.deleteLastPathComponent() }
        return asset.deletingLastPathComponent() == base ? asset : nil
    }

    private static func isSingleMetalAsset(_ path: String) throws -> Bool {
        guard let asset = metalAsset(path) else { return false }
        let base = asset.deletingLastPathComponent()
        let entries = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil).filter { $0.pathExtension == "asset" }
        return entries.count == 1 && entries[0] == asset
    }

    private func ensureXcodeIdle() throws {
        let result = runner.run("/usr/bin/pgrep", ["-f", "(^|/)(Xcode|xcodebuild|metal|metallib|Simulator)( |$)"])
        guard result.status == 1, result.output.isEmpty, result.error.isEmpty else {
            throw failure("Xcode, Simulator or a build tool is running, or activity cannot be verified.")
        }
    }

    private func object(_ string: String) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any] else {
            throw failure("The system returned an unrecognized response.")
        }
        return json
    }

    private func failure(_ message: String) -> CleanFileActionError { CleanFileActionError(message: message) }
}

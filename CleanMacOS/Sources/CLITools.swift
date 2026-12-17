import AppKit
import CoreServices

extension UninstallerService {
    struct App: Encodable {
        let name, path, bundleID: String
        let bytes: Int64
        let used: Date?
    }

    func apps(sort: String?) -> [App] {
        var result = ScannerService.parallelMap(installedApps()) { app in
            let used = MDItemCreate(nil, app.path as CFString).flatMap {
                MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date
            }
            return App(
                name: app.name, path: app.path, bundleID: app.bundleID,
                bytes: ScannerService.calculateDirSize(path: app.path), used: used)
        }
        if sort == "used" {
            result.sort { ($0.used ?? .distantPast) > ($1.used ?? .distantPast) }
        } else if sort != "name" {
            result.sort { $0.bytes > $1.bytes }
        }
        return result
    }

    static func check(_ app: InstalledApp, running: Set<String>) throws {
        let id = app.bundleID.lowercased()
        guard !id.hasPrefix("com.apple."), id != "click.ngoctruong.cleanmacos",
            id != Bundle.main.bundleIdentifier?.lowercased(),
            !["mackit", "cleanmacos", "clean macos"].contains(app.name.lowercased()), !id.contains("/"),
            !["", ".", ".."].contains(id), !["", ".", ".."].contains(app.name)
        else { throw CLIProblem("MacKit and Apple apps must stay installed.") }
        guard !running.contains(app.bundleID), !running.contains(app.path) else {
            throw CLIProblem("Quit \(app.name) first.")
        }
    }

    func resolve(_ name: String) throws -> InstalledApp {
        let matches = installedApps().filter {
            $0.name.lowercased() == name.lowercased() || $0.path == name || $0.bundleID == name
        }
        guard matches.count == 1, let app = matches.first else {
            throw CLIProblem(
                "Choose one installed app. Apple apps cannot be removed. "
                    + matches.map(\.path).joined(separator: ", "))
        }
        try Self.check(
            app,
            running: Set(
                NSWorkspace.shared.runningApplications.flatMap {
                    [$0.bundleIdentifier, $0.bundleURL?.path].compactMap { $0 }
                }))
        return app
    }
}

extension CLITerminal {
    func list(_ title: String, _ rows: [String]) -> String {
        ([paint(Self.cut(title, width), "1")] + rows.map { Self.cut($0, width) }).joined(separator: "\n")
    }

    func files(_ title: String, _ rows: [CLIPicker.Row]) -> String {
        let largest = Double(max(rows.map(\.bytes).max() ?? 1, 1))
        var lines = [paint(title, "1")]
        for entry in rows {
            lines.append(row("", formatBytes(entry.bytes), Double(entry.bytes) / largest, entry.name))
        }
        return lines.joined(separator: "\n")
    }
}

extension CLIExecution {
    func ports() async throws -> Data {

        struct Port: Encodable {
            let port: Int
            let pid: pid_t
            let program: String
            let folder: String?
            let reachable: Bool
        }
        let ports = await PortsService().list()
        if readable && ports.isEmpty { return Data("No open ports. Run mackit ports to check again.".utf8) }
        let folders = ProcessAudit.folders(of: ports.map(\.pid))
        let items = ports.map {
            Port(
                port: $0.port, pid: $0.pid, program: $0.command, folder: folders[$0.pid],
                reachable: !$0.isLocalOnly)
        }
        let programWidth = term.width - 25
        let header = term.column("Port", 5, right: true) + "  " + term.column("Program", programWidth) + "  Reachable from"
        let lines = items.flatMap { item -> [String] in
            let name = item.program + " (" + String(item.pid) + ")"
            let line =
                term.column(String(item.port), 5, right: true) + "  " + term.column(name, programWidth) + "  "
                + (item.reachable ? "Other devices" : "This Mac")
            return [line] + (item.folder.map { [term.paint("       " + CLITerminal.cut(CLITerminal.shortPath($0), term.width - 7), "2")] } ?? [])
        }
        return try output(["items": items], ([term.paint(header, "2")] + lines).joined(separator: "\n"))
    }
    func startup() async throws -> Data {
        let service = LoginItemsService()
        let items = service.list()
        if r.args.isEmpty {
            if readable && items.isEmpty { return Data("No apps open at login. Try mackit apps.".utf8) }
            let w = term.width - 16
            let header = term.column("App", w) + "  At login"
            let lines = items.map { term.column($0.name, w) + "  " + ($0.isMissing ? "App not found" : $0.isEnabled ? "On" : "Off") }
            return try output(["items": items], ([term.paint(header, "2")] + lines).joined(separator: "\n"))
        }
        let matches = items.filter {
            $0.name.lowercased() == r.args[1].lowercased() || $0.path == r.args[1]
        }
        guard matches.count == 1, let item = matches.first, !item.isMissing else {
            throw CLIProblem("Choose one installed app from mackit startup.")
        }
        let enable = r.args[0] == "on"
        guard item.isEnabled != enable else {
            throw CLIProblem("That setting is already \(r.args[0]).")
        }
        if r.yes { if enable { try service.turnOn(item) } else { try service.turnOff(item) } }
        struct Change: Encodable {
            let name: String
            let isDryRun: Bool
            let enabled: Bool
        }
        return try output(
            Change(name: item.name, isDryRun: !r.yes, enabled: enable),
            term.lines([
                item.name + " at login  " + r.args[0],
                r.yes ? "Changed." : "Preview only. Add --yes to confirm.",
            ]))
    }
    func processes() async throws -> Data {
        var pids = r.args.compactMap { pid_t($0) }
        var confirmed = r.yes
        if r.name == "processes" || pids.isEmpty && r["port"] == nil {
            progress.begin("Checking processes")
            let report = try await ProcessAudit.report(all: r["all"] != nil)
            var items = report.items
            if let find = r["find"] {
                items = items.filter {
                    ($0.name + " " + $0.command + " " + ($0.folder ?? "")).localizedCaseInsensitiveContains(
                        find)
                }
            }
            if r["sort"] == "memory" { items.sort { $0.memoryBytes > $1.memoryBytes } }
            if r["sort"] == "age" { items.sort { $0.age > $1.age } }
            if readable && items.isEmpty { return Data("No matching tasks. Try mackit processes --all.".utf8) }
            if r.name == "processes" || !interactive {
                let filtered = ProcessReport(memory: report.memory, items: items)
                return try output(filtered, term.processes(filtered))
            }
            progress.finish()
            let rows = items.map { item in
                CLIPicker.Row(
                    name: item.name + " (" + String(item.pid) + ")", path: item.folder ?? "", reason: item.concerns.joined(separator: ", "),
                    tier: item.canStop ? .review : .manual, process: item)
            }
            let ids = try CLITerminal.pick(
                CLIPicker("Pick tasks to stop", rows, action: "Stop"),
                details: { [items] i in
                    [rows[i].name, items[i].command, CLITerminal.shortPath(rows[i].path), rows[i].reason].flatMap(CLITerminal.current.wrap)
                })
            if ids.isEmpty { return Data() }
            pids = ids.map { items[$0].pid }
            confirmed = true
        }
        let report = try await ProcessAudit.stop(
            pids, isConfirmed: confirmed, progress: progress, port: r["port"].flatMap(Int.init))
        if confirmed { CleanCLI.record(report) }
        return try output(
            report, term.lines(CommandOutput.stop(report).components(separatedBy: "\n")))
    }
    func apps() async throws -> Data {
        progress.begin("Measuring apps")
        let apps = UninstallerService().apps(sort: r["sort"])
        if readable && apps.isEmpty { return Data("No apps found. Check the Applications folder.".utf8) }
        let rows = apps.map {
            CLIPicker.Row(
                name: $0.name + "  " + CLITerminal.date($0.used), path: $0.path,
                bytes: $0.bytes)
        }
        if fromMenu && interactive {
            progress.finish()
            guard let i = try CLITerminal.pick(CLIPicker("Choose an app", rows, menu: true)).first
            else { return Data() }
            return try await CleanCLI.execute(
                CLIRequest(["uninstall", apps[i].path]), progress: progress, readable: readable)
        }
        let largest = Double(max(1, apps.map(\.bytes).max() ?? 1))
        var body = term
        body.width -= 14
        let prefix = body.width >= 75 ? 26 : 21
        let header =
            term.column("Size", 10, right: true) + String(repeating: " ", count: prefix - 10) + term.column("App", body.width - prefix)
            + "  Last used"
        let lines = apps.map { app in
            let name = term.column(app.name, body.width - prefix)
            return body.row("", formatBytes(app.bytes), Double(app.bytes) / largest, name) + "  " + CLITerminal.date(app.used)
        }
        return try output(["items": apps], ([term.paint(header, "2")] + lines).joined(separator: "\n"))
    }
    func big() async throws -> Data {
        let root = r.args.first ?? FileManager.default.homeDirectoryForCurrentUser.path
        var dir: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: (root as NSString).expandingTildeInPath, isDirectory: &dir), dir.boolValue
        else { throw CLIProblem("Choose a folder that exists.") }
        progress.begin("Looking for large files")
        let files = LargeFilesService().scan(
            root: root, minBytes: r.minimum ?? 500_000_000,
            olderThan: r["older"].flatMap { CLIRequest.age($0) }, limit: r.limit ?? 300,
            excludeLibrary: r.args.isEmpty)
        if files.isEmpty && readable {
            let folder = r.args.first.map(CLITerminal.shortPath) ?? "your home folder"
            let next = (r.minimum ?? 500_000_000) > 100_000_000 ? " Try mackit big --min 100MB." : ""
            return Data(CLITerminal.safe("No files over " + (r["min"] ?? "500 MB") + " in " + folder + ", hidden folders left out." + next).utf8)
        }
        let rows = files.map {
            let locked = CleanCLI.bigRestriction($0.path)
            return CLIPicker.Row(
                name: CLITerminal.shortPath($0.path), path: $0.path, reason: locked ?? CLITerminal.date($0.modified), bytes: $0.size,
                tier: locked == nil ? .review : .manual)
        }
        guard interactive else {
            return try output(["items": files], term.files("Large files", rows))
        }
        let sources = files.compactMap { file -> Artifact? in
            guard let identity = file.identity else { return nil }
            let artifact = Artifact(path: file.path, name: file.name, size: file.size, category: .personal,
                                    description: "Selected large file", needsSudo: false)
            guard (try? identity.validate(URL(fileURLWithPath: file.path))) != nil else { return nil }
            return artifact
        }
        return try CleanCLI.trash(rows, app: nil, progress: progress, sources: sources)
    }
    func uninstall() async throws -> Data {
        let service = UninstallerService()
        let app = try service.resolve(r.args[0])
        progress.begin("Checking app files")
        let sources = service.leftovers(for: app)
        let rows = sources.map {
            CleanCLI.uninstallRow($0, facts: FolderInspector.inspect($0.path))
        }
        let message = "A person must confirm in a terminal."
        struct Preview: Encodable {
            let items: [CLIPicker.Row]
            let message: String
        }
        guard interactive else {
            return try output(
                Preview(items: rows, message: message),
                term.list(message, rows.map { formatBytes($0.bytes) + "  " + CLITerminal.shortPath($0.path) }))
        }
        return try CleanCLI.trash(rows, app: app, progress: progress, sources: sources)
    }
}

extension CleanCLI {
    static func trash(_ rows: [CLIPicker.Row], app: InstalledApp?, progress: CLIProgress, sources: [Artifact] = []) throws
        -> Data
    {
        progress.finish()
        if rows.isEmpty { return Data("No files found. Check mackit apps.".utf8) }
        var picker = CLIPicker(app.map { "Uninstall " + $0.name } ?? "Large files", rows)
        if let app { picker.picked = Set(rows.indices.filter { rows[$0].path == app.path && rows[$0].tier != .manual }) }
        let ids = try CLITerminal.pick(
            picker,
            open: {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rows[$0].path)])
            })
        if ids.isEmpty { return Data() }
        progress.begin("Checking selected files")
        let before = ScannerService().getDiskInfo()?.freeStr
        let open = OpenFiles.paths()
        let selected = ids.map { rows[$0] }
        var skipped = [CleanReport.Entry]()
        var ready = [Artifact]()
        for row in selected {
            do {
                _ = try trashTargets([row], app: app, open: open, inspect: FolderInspector.inspect)
                guard let source = sources.first(where: { $0.path == row.path }) else {
                    throw CLIProblem("No scan identity. Scan again before removing this item.")
                }
                ready.append(source)
            } catch {
                skipped.append(
                    .init(
                        path: row.path, size: formatBytes(row.bytes), error: error.localizedDescription,
                        name: row.name))
            }
        }
        if let app {
            let current = try UninstallerService().resolve(app.path)
            guard current.bundleID == app.bundleID else {
                throw CLIProblem("The app changed. Check it again.")
            }
        }
        let cleaner = CleanerService()
        let results: [DeleteResult]
        if let app {
            results = CleanUninstallSafety.remove(app: app, selected: ready, cleaner: cleaner).deleted
        } else {
            results = cleaner.moveToTrash(ready).deleted
        }
        let entries = results.map {
            CleanReport.Entry(path: $0.path, size: formatBytes($0.size), error: $0.error, name: $0.name, bytes: $0.size)
        }
        let report = CleanReport(
            date: .now, isDryRun: false, deleted: [], movedToTrash: entries.filter { $0.error == nil },
            failed: skipped + entries.filter { $0.error != nil }, freed: "0 B",
            diskFree: ScannerService().getDiskInfo()?.freeStr)
        record(report)
        let kept = rows.count - report.movedToTrash.count
        let footer = app == nil ? "" : "\nMacKit kept \(kept) \(kept == 1 ? "file":"files")."
        return Data((CLITerminal.current.results(report, before: before) + footer).utf8)
    }

    static func uninstallRow(_ artifact: Artifact, facts: ItemFacts) -> CLIPicker.Row {
        let signIn = facts.hasSignInData || CleanPolicy.isSignInName(artifact.name.lowercased())
        let reason =
            signIn
            ? "Holds your sign-in for this app. MacKit keeps it."
            : facts.isUnreadable ? "MacKit could not read this file." : facts.hasGitClone ? "Contains a project." : artifact.description
        return .init(
            name: artifact.name, path: artifact.path, reason: reason, bytes: artifact.size,
            tier: signIn || facts.isUnreadable || facts.hasGitClone ? .manual : .review)
    }

    static func bigRestriction(_ path: String) -> String? {
        let lower = path.lowercased()
        if CleanPolicy.isSignInName((lower as NSString).lastPathComponent) { return "Holds sign-in information" }
        if lower.contains(".app/") || lower.hasSuffix(".app") || lower.hasPrefix("/applications/") || lower.hasPrefix("/system/") {
            return "Part of an app or macOS"
        }
        if lower.contains("/library/") && !lower.contains("/screenrecordings/") { return "An app keeps its data here" }
        return nil
    }

    static func trashTargets(
        _ rows: [CLIPicker.Row], app: InstalledApp?, open: Set<String>?, inspect: (String) -> ItemFacts
    ) throws -> [Artifact] {
        return try rows.map { row in
            let path = CleanPolicy.normalized(row.path)
            let facts = inspect(row.path)
            guard row.tier != .manual, !facts.hasSignInData, !facts.isUnreadable, !facts.hasSocket,
                !facts.hasGitClone,
                !CleanPolicy.isSignInName((path as NSString).lastPathComponent.lowercased()),
                open?.contains(path) == false,
                CleanPolicy.normalized(URL(fileURLWithPath: row.path).resolvingSymlinksInPath().path)
                    == path,
                app != nil || (bigRestriction(path) == nil && GitProject.state(of: row.path)?.hasTrackedFiles != true)
            else {
                throw CLIProblem("Keep \(row.name). It is protected, in use or could not be checked.")
            }
            return Artifact(
                path: row.path, name: row.name, size: row.bytes, category: .system, description: row.reason,
                needsSudo: false)
        }
    }
}

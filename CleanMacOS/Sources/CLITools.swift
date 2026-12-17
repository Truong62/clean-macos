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
  func list(_ title: String, _ rows: [String], more: String? = nil) -> String {
    var lines = [paint(Self.cut(title, width), "1")]
    lines += rows.prefix(more == nil ? rows.count : 5).map { Self.cut($0, width) }
    if let more, rows.count > 5 { lines.append(pair("\(rows.count-5) more", more)) }
    return lines.joined(separator: "\n")
  }

  func files(_ title: String, _ rows: [CLIPicker.Row], limit: Int? = nil) -> String {
    let largest = Double(max(rows.map(\.bytes).max() ?? 1, 1))
    var lines = [paint(title, "1")]
    for entry in rows.prefix(limit ?? rows.count) {
      lines.append(row("", formatBytes(entry.bytes), Double(entry.bytes) / largest, entry.name))
    }
    if let limit, rows.count > limit {
      lines.append(
        pair(
          "\(rows.count-limit) more",
          title == "Apps and last use" ? "mackit apps --json" : "mackit big --limit \(rows.count)"))
    }
    return lines.joined(separator: "\n")
  }
}

extension CleanCLI {
  static func tools(_ r: CLIRequest, progress: CLIProgress, readable: Bool, fromMenu: Bool)
    async throws -> Data
  {
    let term = CLITerminal.current
    let interactive = readable && term.interactive
    func output(_ value: some Encodable, _ text: @autoclosure () -> String) throws -> Data {
      if readable { return Data(text().utf8) }
      return try encode(value, pretty: true)
    }
    switch r.name {
    case "ports":
      struct Port: Encodable {
        let port: Int
        let pid: pid_t
        let program: String
        let folder: String?
        let reachable: Bool
      }
      let ports = await PortsService().list()
      let folders = ProcessAudit.folders(of: ports.map(\.pid))
      let items = ports.map {
        Port(
          port: $0.port, pid: $0.pid, program: $0.command, folder: folders[$0.pid],
          reachable: !$0.isLocalOnly)
      }
      return try output(
        ["items": items],
        term.list(
          "Open ports",
          items.map {
            String(format: "%5d  %6d  ", $0.port, $0.pid)
              + ($0.reachable ? "Network  " : "This Mac ") + $0.program + "  " + ($0.folder ?? "")
          }, more: fromMenu ? nil : "mackit ports --json"))
    case "startup":
      let service = LoginItemsService()
      let items = service.list()
      if r.args.isEmpty {
        return try output(
          ["items": items],
          term.list(
            "Opens at login", items.map { $0.name + "  " + $0.statusLabel },
            more: fromMenu ? nil : "mackit startup --json"))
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
    case "processes", "stop":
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
        let labels = items.map {
          String(format: "%6d  %5.1f%%  ", $0.pid, $0.cpuPercent) + $0.memory + "  " + $0.runningFor
            + "  " + $0.name
        }
        if r.name == "processes" || !interactive {
          return try output(
            ProcessReport(memory: report.memory, items: items),
            term.list(
              "Memory in use  " + report.memory.used + " of " + report.memory.total, labels,
              more: r["all"] == nil ? "mackit processes --all" : nil))
        }
        progress.finish()
        let rows = items.enumerated().map { i, item in
          CLIPicker.Row(
            name: labels[i], path: item.folder ?? "", reason: item.concerns.joined(separator: ", "),
            tier: item.canStop ? .review : .manual)
        }
        let ids = try CLITerminal.pick(
          CLIPicker("Pick tasks to stop", rows, action: "Stop"),
          details: { [labels, items] i in
            [labels[i], items[i].command, rows[i].path, rows[i].reason]
          })
        if ids.isEmpty { return Data() }
        pids = ids.map { items[$0].pid }
        confirmed = true
      }
      let report = try await ProcessAudit.stop(
        pids, isConfirmed: confirmed, progress: progress, port: r["port"].flatMap(Int.init))
      if confirmed { record(report) }
      return try output(
        report, term.lines(CommandOutput.stop(report).components(separatedBy: "\n")))
    case "apps":
      progress.begin("Measuring apps")
      let apps = UninstallerService().apps(sort: r["sort"])
      let rows = apps.map {
        CLIPicker.Row(
          name: $0.name + "  " + ($0.used?.formatted() ?? "Last use unknown"), path: $0.path,
          bytes: $0.bytes)
      }
      if fromMenu && interactive {
        progress.finish()
        guard let i = try CLITerminal.pick(CLIPicker("Choose an app", rows, menu: true)).first
        else { return Data() }
        return try await execute(
          CLIRequest(["uninstall", apps[i].path]), progress: progress, readable: readable)
      }
      return try output(["items": apps], term.files("Apps and last use", rows, limit: 5))
    case "big":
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
      let rows = files.map {
        CLIPicker.Row(name: $0.path, path: $0.path, reason: $0.modified.formatted(), bytes: $0.size)
      }
      guard interactive else {
        return try output(["items": files], term.files("Large files", rows, limit: r.limit ?? 5))
      }
      return try trash(rows, app: nil, progress: progress)
    case "uninstall":
      let service = UninstallerService()
      let app = try service.resolve(r.args[0])
      progress.begin("Checking app files")
      let rows = service.leftovers(for: app).map {
        let facts = FolderInspector.inspect($0.path)
        let keep = facts.hasSignInData || facts.isUnreadable || facts.hasGitClone
        return CLIPicker.Row(
          name: $0.name, path: $0.path,
          reason: keep ? "May contain sign-ins or personal files" : $0.description, bytes: $0.size,
          tier: keep ? .manual : .review)
      }
      let message = "A person must confirm in a terminal."
      struct Preview: Encodable {
        let items: [CLIPicker.Row]
        let message: String
      }
      guard interactive else {
        return try output(
          Preview(items: rows, message: message),
          term.list(message, rows.map { formatBytes($0.bytes) + "  " + $0.path }))
      }
      return try trash(rows, app: app, progress: progress)
    default: throw CleanCLIError.usage
    }
  }
}

extension CleanCLI {
  static func trash(_ rows: [CLIPicker.Row], app: InstalledApp?, progress: CLIProgress) throws
    -> Data
  {
    progress.finish()
    var picker = CLIPicker(app.map { "Uninstall " + $0.name } ?? "Large files", rows)
    if app != nil { picker.picked = Set(rows.indices.filter { rows[$0].tier != .manual }) }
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
        ready += try trashTargets([row], app: app, open: open, inspect: FolderInspector.inspect)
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
    var results = cleaner.moveToTrash(ready.map(\.path)).deleted
    if let app {
      let retry = Set(results.filter { !$0.success && $0.retryableAsAdmin }.map(\.path))
      if !retry.isEmpty, (try? UninstallerService().resolve(app.path).bundleID) == app.bundleID {
        let retried = cleaner.moveToTrashPrivileged(ready.filter { retry.contains($0.path) })
          .deleted
        results = results.filter { !retry.contains($0.path) } + retried
      }
    }
    let entries = results.map {
      CleanReport.Entry(path: $0.path, size: formatBytes($0.size), error: $0.error, name: $0.name)
    }
    let report = CleanReport(
      date: .now, isDryRun: false, deleted: [], movedToTrash: entries.filter { $0.error == nil },
      failed: skipped + entries.filter { $0.error != nil }, freed: "0 B",
      diskFree: ScannerService().getDiskInfo()?.freeStr)
    record(report)
    return Data(CLITerminal.current.results(report, before: before).utf8)
  }

  static func trashTargets(
    _ rows: [CLIPicker.Row], app: InstalledApp?, open: Set<String>?, inspect: (String) -> ItemFacts
  ) throws -> [Artifact] {
    let home = CleanPolicy.normalized(FileManager.default.homeDirectoryForCurrentUser.path)
    return try rows.map { row in
      let path = CleanPolicy.normalized(row.path)
      let facts = inspect(row.path)
      guard row.tier != .manual, !facts.hasSignInData, !facts.isUnreadable, !facts.hasSocket,
        !facts.hasGitClone,
        !CleanPolicy.isSignInName((path as NSString).lastPathComponent.lowercased()),
        open?.contains(path) == false,
        CleanPolicy.normalized(URL(fileURLWithPath: row.path).resolvingSymlinksInPath().path)
          == path,
        !CleanPolicy.personalHomeFolders.contains(where: {
          path.hasPrefix(home + "/" + $0 + "/") || path == home + "/" + $0
        }),
        app != nil
          || (!path.hasPrefix("/Applications/") && !path.hasPrefix("/System/")
            && !path.contains(".app/") && GitProject.state(of: row.path)?.hasTrackedFiles != true)
      else {
        throw CLIProblem("Keep \(row.name). It is protected, in use or could not be checked.")
      }
      return Artifact(
        path: row.path, name: row.name, size: row.bytes, category: .system, description: row.reason,
        needsSudo: false)
    }
  }
}

import AppKit

extension CleanCLI {
  static func execute(
    _ r: CLIRequest, progress: CLIProgress, readable: Bool, fromMenu: Bool = false
  ) async throws -> Data {
    let term = CLITerminal.current
    func output(_ value: some Encodable, _ text: @autoclosure () -> String) throws -> Data {
      if readable { return Data(text().utf8) }
      return try encode(value, pretty: true)
    }
    if r.name == "help" { return try output(["help": r.help], r.help) }
    let disk = ScannerService().getDiskInfo()
    switch r.name {
    case "status":
      let last = ScanReport.last()
      let memory = ProcessService().memoryUsage()
      let heavy = try ProcessAudit.samples().max { $0.memoryBytes < $1.memoryBytes }
      let junk = last?.items.filter { $0.tier == .safe }.map(\.bytes).reduce(Int64(0), +)
      let fields: [String: String] = [
        "diskUsed": disk?.usedStr ?? "unknown", "diskFree": disk?.freeStr ?? "unknown",
        "memory": formatBytes(Int64(memory.usedBytes)) + " of "
          + formatBytes(Int64(memory.totalBytes)),
        "toCheckFirst": last?.totals["review"]?.size ?? (last == nil ? "unknown":"0 B"), "junk": junk.map { formatBytes($0) } ?? "unknown",
        "lastScan": last?.date.formatted() ?? "never",
        "heaviest": heavy.map { $0.name + " " + formatBytes($0.memoryBytes) } ?? "unknown",
        "fullDiskAccess": AppViewModel.probeFullDiskAccess() ? "on" : "off",
      ]
      return try output(
        fields,
        (term.disk(disk) + [
          "Memory  " + fields["memory"]!,
          last == nil ? "No scan yet. Run mackit scan" : "Last scan  " + fields["lastScan"]!,
          last == nil ? "" : "Safe to remove  "+fields["junk"]!+"   Check first  "+fields["toCheckFirst"]!,
          CLITerminal.cut("Most memory  " + fields["heaviest"]!, term.width),
          "Full Disk Access  " + fields["fullDiskAccess"]!,
        ]).joined(separator: "\n"))
    case "history":
      let entries = CleanHistory.recent(limit: r.limit ?? Int.max, names: true)
      return try output(
        ["items": entries],
        entries.isEmpty ? "Nothing yet." : term.list("History", entries))
    case "processes", "stop", "ports", "startup", "apps":
      return try await tools(r, progress: progress, readable: readable, fromMenu: fromMenu)
    case "show" where r.args[0].allSatisfy(\.isNumber):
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
      return try output(
        info,
        term.lines([
          info.description, item.command, item.folder ?? "Folder unknown", item.runningFor,
          "CPU \(item.cpuPercent)%  " + item.memory,
          "Parent " + info.parent, "Ports \(ports)", item.concerns.joined(separator: ", "),
          item.canStop ? "Can be stopped" : "Cannot be stopped",
        ]))
    default: break
    }
    if !AppViewModel.probeFullDiskAccess() {
      CLIEnvironment.retryWithAppPermission()
      throw CleanCLIError.noDiskAccess
    }
    if ["big", "uninstall"].contains(r.name) {
      return try await tools(r, progress: progress, readable: readable, fromMenu: fromMenu)
    }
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
        try reveal(item)
        return try output(["path": item.path], CLITerminal.safe(item.path))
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
        item.details(details.biggest, command: command).flatMap(term.wrap).joined(separator: "\n"))
    }
    guard r.name == "scan" || r.name == "clean" else { throw CleanCLIError.usage }
    let rows = try scan.filtered(r)
    if rows.isEmpty && readable && (r.name == "scan" || r.flags.isEmpty && r.args.isEmpty) { return Data("No items found. Try mackit scan --all.".utf8) }
    if r.name == "scan" {
      let report = ScanReport(rows: Array(rows.prefix(r.limit ?? Int.max)), diskFree: scan.diskFree)
      return try output(
        report, term.scan(report, limit: r["all"] != nil || r.limit != nil ? Int.max : 5))
    }
    let names = Dictionary(scan.items.map { ($0.path,$0.name) },uniquingKeysWith:{ a,_ in a })
    if r.flags.isEmpty && r.args.isEmpty {
      progress.finish()
      guard term.interactive else { return Data(term.scan(scan).utf8) }
      let picker = CLIPicker(
        "Pick what to remove",
        rows.map {
          .init(
            name: $0.name, path: $0.path, reason: $0.reason, bytes: $0.bytes, tier: $0.tier,
            type: $0.type)
        }, header: disk.map { $0.freeStr + " free of " + $0.totalStr } ?? "")
      let ids = try CLITerminal.pick(
        picker,
        details: { i in
          rows[i].details(rows[i].inside, command: scan.command(rows[i]))
        }, open: { try reveal(rows[$0]) })
      if ids.isEmpty { return Data() }
      let result = remove(ids.map { inventory[$0] }, confirmed: true, progress: progress,names:names)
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
    let report = remove(chosen, confirmed: r.yes, progress: progress,names:names)
    if r.yes { return try output(report, term.results(report, before: disk?.freeStr)) }
    return try output(report, term.lines(CommandOutput.clean(report).components(separatedBy: "\n")))
  }

  static func reveal(_ item: ScanReport.Item) throws {
    let paths = item.members.isEmpty ? [item.path] : item.members.map(\.path)
    guard paths.allSatisfy({ $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) })
    else { throw CLIProblem("No file to show in Finder.") }
    NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
  }

  static func remove(_ items: [CleanItem], confirmed: Bool, progress: CLIProgress,names:[String:String]) -> CleanReport {
    if !confirmed { return CleanAgent().clean(items, isConfirmed: false,names:names) }
    progress.begin("Checking selected items")
    let (ready, skipped) = CleanInventory.recheck(items)
    let result = CleanAgent().clean(ready, isConfirmed: true, progress: progress,names:names)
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

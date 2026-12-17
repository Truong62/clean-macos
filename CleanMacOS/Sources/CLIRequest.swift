import Foundation

struct CLIProblem: LocalizedError {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
}

struct CLIRequest: Equatable {
  static let guides = [
    "scan": [
      "Find items by size, kind or safety.", "scan --type caches --min 1GB",
      "scan --tier safe --sort age --all",
    ],
    "clean": [
      "Preview removal. Add --yes to confirm.", "clean --safe --except k7f2m", "clean k7f2m --yes",
    ],
    "show": ["See one item or process.", "show k7f2m", "show 123"],
    "open": ["Reveal an item in Finder.", "open k7f2m", "open ~/Library/Caches/Firefox"],
    "status": ["Check disk space and memory.", "status", "status --json"],
    "history": ["See recent changes.", "history", "history --limit 20"],
    "processes": [
      "See what uses power or memory.", "processes --sort memory", "processes --all --find Safari",
    ],
    "stop": ["Preview stopping a task.", "stop 123 456", "stop --port 3000"],
    "big": ["Find large files.", "big ~/Downloads --min 500MB", "big --older 6m --limit 20"],
    "apps": ["List installed apps.", "apps --sort name", "apps --sort used"],
    "uninstall": [
      "Check an app before moving it to the Trash.", "uninstall Firefox",
      "uninstall 'Google Chrome'",
    ],
    "startup": ["Check what opens at login.", "startup off Slack", "startup on Slack --yes"],
    "ports": ["See open ports.", "ports", "ports --json"],
    "help": ["See command examples.", "help scan", "help clean"],
  ]
  static let options = [
    "scan": "tier type min find sort limit all", "clean": "safe system path yes type min except",
    "processes": "all sort find", "stop": "pid port yes", "big": "min older limit", "apps": "sort",
    "startup": "yes", "history": "limit",
  ]
  var name: String
  var args = [String]()
  var flags = [String: [String]]()
  subscript(_ key: String) -> String? { flags[key]?.first }
  var yes: Bool { self["yes"] != nil }
  var limit: Int? { self["limit"].flatMap(Int.init) }
  var minimum: Int64? { self["min"].flatMap(Self.size) }

  static func age(_ value: String, now: Date = .now) -> Date? {
    guard let n = Int(value.dropLast()), n > 0, n <= 100000,
      let unit = ["d": Calendar.Component.day, "m": .month, "y": .year][String(value.suffix(1))]
    else { return nil }
    return Calendar.current.date(byAdding: unit, value: -n, to: now)
  }

  static func size(_ input: String) -> Int64? {
    let s = input.uppercased()
    let digits = s.prefix { $0.isNumber || $0 == "." }
    guard let value = Double(digits), value > 0,
      let factor = ["K": 1e3, "KB": 1e3, "M": 1e6, "MB": 1e6, "G": 1e9, "GB": 1e9][
        String(s.dropFirst(digits.count))],
      value * factor < Double(Int64.max), value * factor >= 1
    else { return nil }
    return Int64(value * factor)
  }

  static func wrong(_ word: String, _ choices: [String]) -> CLIProblem {
    func distance(_ other: String) -> Int {
      var row = Array(0...other.count)
      for a in word.prefix(80) {
        var next = [row[0] + 1]
        for (i, b) in other.enumerated() {
          next.append(min(row[i] + (a == b ? 0 : 1), row[i + 1] + 1, next[i] + 1))
        }
        row = next
      }
      return row.last!
    }
    let match = choices.min { distance($0) < distance($1) } ?? "--help"
    return CLIProblem("Unknown \(word). Did you mean \(match)?")
  }

  init(_ input: [String], interactive: Bool = false) throws {
    var words = input[...]
    name = words.popFirst() ?? "help"
    if name == "--help" { name = "help" }
    guard Self.guides[name] != nil else { throw Self.wrong(name, Array(Self.guides.keys)) }
    if words.first == "--help" {
      args = [name]
      name = "help"
      return
    }
    let choices = (Self.options[name] ?? "").split(separator: " ").map { "--" + $0 }
    while let word = words.popFirst() {
      guard word.hasPrefix("-") else {
        args.append(word)
        continue
      }
      if name == "clean" && word == "--review" {
        throw CLIProblem("Choose review items one at a time by id, name or path.")
      }
      guard choices.contains(word) else { throw Self.wrong(word, choices + ["--help"]) }
      let key = String(word.dropFirst(2))
      guard flags[key] == nil || ["path", "except", "pid"].contains(key) else {
        throw CLIProblem("Repeated \(word)")
      }
      var value = "true"
      if !["yes", "safe", "system", "all"].contains(key) {
        guard let next = words.popFirst(), !next.isEmpty, !next.hasPrefix("--") else {
          throw CLIProblem("Missing value for \(word)")
        }
        value = next
      }
      flags[key, default: []].append(value)
    }
    let allowed = [
      "tier": CleanTier.allCases.map(\.rawValue), "type": ArtifactCategory.allCases.map(\.rawValue),
      "sort": name == "apps"
        ? ["size", "name", "used"]
        : name == "processes" ? ["cpu", "memory", "age"] : ["size", "name", "age"],
    ]
    for (key, list) in allowed {
      if let value = self[key], !list.contains(value) { throw Self.wrong(value, list) }
    }
    if self["min"] != nil && minimum == nil { throw CLIProblem("Use a size like 500MB.") }
    if self["limit"] != nil && ((limit ?? 0) <= 0 || self["all"] != nil) {
      throw CLIProblem("Use a positive limit without --all.")
    }
    if interactive && input.count == 1 && ["clean", "stop"].contains(name) { return }
    let invalid = CLIProblem("Check the arguments. Try mackit help \(name).")
    switch name {
    case "help":
      guard args.count <= 1 else { throw invalid }
      if let key = args.first, Self.guides[key] == nil {
        throw Self.wrong(key, Array(Self.guides.keys))
      }
    case "startup":
      guard args.isEmpty && !yes || args.count == 2 && ["on", "off"].contains(args[0]) else {
        throw invalid
      }
    case "big":
      guard args.count <= 1, (limit ?? 1) <= Int(Int32.max) else { throw invalid }
      if let age = self["older"], Self.age(age) == nil {
        throw CLIProblem("Use an age like 30d, 6m or 1y.")
      }
    case "show", "open", "uninstall": guard args.count == 1 else { throw invalid }
    case "clean":
      args += flags["path"] ?? []
      let groups = ["safe", "system"].filter { self[$0] != nil }
      guard
        groups.count == 1 && args.isEmpty
          || groups.isEmpty && !args.isEmpty && self["except"] == nil && minimum == nil
            && self["type"] == nil
      else { throw invalid }
    case "stop":
      args += flags["pid"] ?? []
      if let port = self["port"] {
        guard args.isEmpty, (1...65535).contains(Int(port) ?? 0) else { throw invalid }
        return
      }
      guard !args.isEmpty, args.allSatisfy({ (pid_t($0) ?? 0) > 1 }) else { throw invalid }
    default: guard args.isEmpty else { throw invalid }
    }
  }

  var help: String {
    let keys = args.isEmpty ? Self.guides.keys.sorted() : args
    return keys.map { key in
      let guide = Self.guides[key]!
      let options = (Self.options[key] ?? "").split(separator: " ").map { "--" + $0 }.joined(
        separator: " ")
      return "mackit \(key)  \(guide[0])"
        + (args.isEmpty ? "" : "\n\(options)\n  mackit \(guide[1])\n  mackit \(guide[2])")
    }.joined(separator: "\n")
  }
}

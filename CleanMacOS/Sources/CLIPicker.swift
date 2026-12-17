import Foundation

struct CLIPicker {
  struct Row: Encodable {
    let name: String
    var path = ""
    var reason = ""
    var bytes: Int64 = 0
    var tier: CleanTier = .review
    var type = ""
  }

  let title: String
  let rows: [Row]
  var header = ""
  var action = "Remove"
  var menu = false
  var picked = Set<Int>()
  var index = 0
  var query = ""
  var searching = false
  var byName = false
  var type = ""
  var confirming = false
  var accept = false
  var details = [String]()
  var offset = 0

  init(
    _ title: String, _ rows: [Row], header: String = "", action: String = "Remove",
    menu: Bool = false
  ) {
    self.title = title
    self.rows = rows
    self.header = header
    self.action = action
    self.menu = menu
    picked = Set(rows.indices.filter { rows[$0].tier == .safe })
  }

  var visible: [Int] {
    let matches = rows.indices.filter {
      (type.isEmpty || rows[$0].type == type)
        && (query.isEmpty
          || (rows[$0].name + " " + rows[$0].path).localizedCaseInsensitiveContains(query))
    }
    let ordered =
      byName
      ? matches.sorted {
        rows[$0].name.localizedStandardCompare(rows[$1].name) == .orderedAscending
      } : matches
    if menu { return ordered }
    return CLITerminal.groups.flatMap { group in ordered.filter { rows[$0].tier == group.0 } }
  }

  enum Event: Equatable {
    case quit, finish
    case show(Int)
    case open(Int)
    case stay
  }

  mutating func key(_ key: String, page: Int) -> Event {
    if key == "interrupt" { return .quit }
    if searching {
      switch key {
      case "esc":
        query = ""
        searching = false
      case "enter": searching = false
      case "delete": if !query.isEmpty { query.removeLast() }
      default: if key.count == 1 { query += key }
      }
      index = 0
      return .stay
    }
    if key == "q" { return .quit }
    if !details.isEmpty {
      if ["left", "esc"].contains(key) {
        details = []
        offset = 0
      } else if ["down", "j", "pgdn"].contains(key) {
        offset = min(details.count - 1, offset + 1)
      } else if ["up", "k", "pgup"].contains(key) {
        offset = max(0, offset - 1)
      } else if key == "o" {
        return .open(visible[index])
      }
      return .stay
    }
    if confirming {
      if key == "y" || key == "enter" && accept { return .finish }
      if ["up", "down", "left", "right", "j", "k"].contains(key) { accept.toggle() }
      if ["esc", "enter"].contains(key) {
        confirming = false
        accept = false
      }
      return .stay
    }
    let list = visible
    switch key {
    case "esc": return .quit
    case "home": index = 0
    case "end": index = list.count - 1
    case "up", "k": index -= 1
    case "down", "j": index += 1
    case "pgup": index -= page
    case "pgdn": index += page
    case "/": searching = true
    case "s" where !menu:
      byName.toggle()
      index = 0
    case "t" where !menu:
      let types = [""] + Set(rows.map(\.type)).subtracting([""]).sorted()
      type = types[((types.firstIndex(of: type) ?? 0) + 1) % types.count]
      index = 0
    case "a" where !menu:
      let safe = Set(rows.indices.filter { rows[$0].tier == .safe })
      if safe.isSubset(of: picked) { picked.subtract(safe) } else { picked.formUnion(safe) }
    case " " where !menu && !list.isEmpty:
      let i = list[index]
      if rows[i].tier != .manual && !picked.insert(i).inserted { picked.remove(i) }
    case "o" where !menu && !list.isEmpty: return .open(list[index])
    case "right" where !menu && !list.isEmpty: return .show(list[index])
    case "enter":
      if menu && !list.isEmpty {
        picked = [list[index]]
        return .finish
      }
      if !picked.isEmpty { confirming = true }
    default: break
    }
    index = max(0, min(index, list.count - 1))
    return .stay
  }

  func render(_ t: CLITerminal) -> [String] {
    func cut(_ s: String) -> String { CLITerminal.cut(s, t.width) }
    func total(_ ids: [Int]) -> String {
      "\(ids.count) picked"
        + (action == "Stop" ? "" : ", " + formatBytes(ids.reduce(0) { $0 + rows[$1].bytes }))
    }
    let selected = picked.sorted()
    if confirming {
      let trash = selected.filter { rows[$0].tier == .review }
      let permanent = selected.filter { rows[$0].tier != .review }
      var lines = [t.paint("Check your choices", "1"), ""]
      if action == "Stop" {
        lines += ["Stop these tasks and their child tasks"]
      } else {
        lines += ["Delete for good  " + total(permanent), "Move to Trash  " + total(trash)]
        if permanent.contains(where: { rows[$0].tier == .system }) {
          lines.append("macOS will ask for a password.")
        }
      }
      lines += selected.prefix(max(0, t.height - 10)).map {
        cut(
          (action == "Stop" ? "  " : rows[$0].tier == .review ? "Trash  " : "Delete  ")
            + rows[$0].name)
      }
      return lines + [
        "", total(selected), "", accept ? "  Go back" : "> Go back",
        (accept ? "> " : "  ") + action, "Enter to choose   y to confirm   esc to go back",
      ]
    }
    if !details.isEmpty {
      return details.dropFirst(offset).flatMap(t.wrap).prefix(max(1, t.height - 2)) + [
        "← back   ↑↓ scroll   o Finder"
      ]
    }
    var lines = [t.paint(t.pair(title, header), "1")]
    let list = visible
    if menu {
      let first = max(0, index - t.height + 3)
      for i in first..<min(list.count, first + t.height - 2) {
        let row = rows[list[i]]
        let name = CLITerminal.cut(row.name, t.width - 4)
        lines.append(
          (i == index ? "> " : "  ") + name + "  "
            + t.paint(CLITerminal.cut(row.reason, t.width - 4 - CLITerminal.length(name)), "2"))
      }
      return lines + [searching ? cut("Find " + query) : "↑↓ move   enter choose   q quit"]
    }
    let largest = Double(max(1, rows.map(\.bytes).max() ?? 1))
    var body = [String]()
    let start = max(0, index - max(0, t.height - 13))
    var previous: CleanTier?
    for i in start..<list.count {
      let id = list[i]
      let row = rows[id]
      if previous != row.tier {
        previous = row.tier
        let label =
          row.tier == .system
          ? "macOS asks for a password"
          : row.tier == .review
            ? (action == "Stop" ? "Can stop" : "Check first, goes to the Trash")
            : row.tier == .safe ? "Safe to remove" : "Cannot pick"
        let group = list.filter { rows[$0].tier == row.tier }
        let amount =
          action == "Stop" ? "" : formatBytes(group.reduce(0) { $0 + rows[$1].bytes }) + ", "
        body.append(
          t.paint(
            t.pair(label, amount + CLITerminal.count(group.count)), row.tier == .review ? "1;33" : "1"))
      }
      let prefix = (index == i ? "> " : "  ") + (picked.contains(id) ? "[x]" : "[ ]")
      let line =
        action == "Stop"
        ? cut(prefix + " " + row.name)
        : t.row(prefix, formatBytes(row.bytes), Double(row.bytes) / largest, row.name)
      body.append(row.tier == .manual ? t.paint(line, "2") : line)
      if body.count >= t.height - 8 { break }
    }
    lines += body
    if !list.isEmpty {
      let row = rows[list[index]]
      lines.append(t.paint(cut(row.reason), "2"))
      let path = t.wrap(row.path)
      if path.count <= t.height - lines.count - 3 {
        lines += path
      } else {
        lines.append(cut(row.path))
      }
    } else {
      lines.append("No matching items")
    }
    lines += [
      t.pair(total(selected), type + " " + query),
      searching ? cut("Find " + query) : "↑↓ move   space pick   → details   o Finder   a all safe",
      "/ find   s sort   t type   enter next   q quit",
    ]
    return lines
  }
}

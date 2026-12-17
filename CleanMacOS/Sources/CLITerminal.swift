import Foundation

struct CLITerminal {
  var width: Int
  var height: Int
  var color: Bool

  static var current: Self {
    var size = winsize()
    _ = ioctl(1, TIOCGWINSZ, &size)
    return Self(
      width: min(110, size.ws_col == 0 ? 80 : Int(size.ws_col)), height: Int(size.ws_row),
      color: isatty(1) == 1 && getenv("NO_COLOR") == nil
        && ProcessInfo.processInfo.environment["TERM"] != "dumb")
  }

  static func safe(_ text: String) -> String {
    String(
      String.UnicodeScalarView(
        text.unicodeScalars.map {
          CharacterSet.controlCharacters.contains($0) && $0.value != 0x200d
            || CharacterSet.newlines.contains($0) ? "�" : $0
        }))
  }

  static func cells(_ c: Character) -> Int {
    let u = c.unicodeScalars.first!
    if u.value < 128 && c.unicodeScalars.count == 1 { return 1 }
    if u.properties.isEmojiPresentation || c.unicodeScalars.contains("\u{fe0f}") { return 2 }
    switch u.value {
    case 0x1100...0x115f, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe6f,
      0xff01...0xff60, 0x20000...0x3fffd:
      return 2
    default: return 1
    }
  }

  static func length(_ s: String) -> Int { s.reduce(0) { $0 + cells($1) } }

  static func cut(_ text: String, _ n: Int) -> String {
    guard n > 0 else { return "" }
    let s = safe(text)
    guard length(s) > n else { return s }
    func take(_ chars: some Sequence<Character>, _ space: Int) -> String {
      var left = space
      return String(
        chars.prefix {
          left -= cells($0)
          return left >= 0
        })
    }
    return take(s, n / 2) + "…" + String(take(s.reversed(), (n - 1) / 2).reversed())
  }

  func wrap(_ text: String) -> [String] {
    var lines = [""]
    var used = 0
    for c in Self.safe(text) {
      let n = Self.cells(c)
      if used + n > width {
        lines.append("")
        used = 0
      }
      lines[lines.count - 1].append(c)
      used += n
    }
    return lines
  }

  func paint(_ text: String, _ code: String) -> String {
    color ? "\u{1b}[\(code)m\(text)\u{1b}[0m" : text
  }

  func pair(_ lhs: String, _ rhs: String) -> String {
    let right = Self.cut(rhs, width - 1)
    let space = width - Self.length(right)
    let left = Self.cut(lhs, space - 1)
    return left + String(repeating: " ", count: space - Self.length(left)) + right
  }

  func lines(_ rows: [String]) -> String {
    rows.map { Self.cut($0, width) }.joined(separator: "\n")
  }

  func bar(_ fraction: Double, _ n: Int, fill: String = " ") -> String {
    let used = min(n, max(fraction > 0 ? 1 : 0, Int((fraction * Double(n)).rounded())))
    return paint(String(repeating: "█", count: used), "36")
      + String(repeating: fill, count: n - used)
  }

  func disk(_ disk: DiskInfo?) -> [String] {
    guard let disk else { return ["MacKit"] }
    return [
      paint(pair("MacKit", "\(disk.freeStr) free of \(disk.totalStr)"), "1"),
      bar(disk.usedPercent / 100, max(0, width - 12), fill: "░")
        + "  \(Int(disk.usedPercent))% used",
    ]
  }

  func row(_ key: String, _ size: String, _ fraction: Double, _ name: String) -> String {
    let number = String(repeating: " ", count: max(0, 10 - Self.length(size))) + size
    let n = width >= 75 ? 12 : 7
    return key + paint(number, "1") + "  " + bar(fraction, n) + "  "
      + Self.cut(name, width - n - 4 - Self.length(key + number))
  }

  static func count(_ n: Int) -> String {
    n == 1 ? "1 item" : "\(n) items"
  }

  static let groups: [(CleanTier, String)] = [
    (.safe, "Safe to remove"), (.review, "Check first"), (.system, "Needs an administrator"),
    (.manual, "Keep or review in MacKit"),
  ]

  func scan(_ report: ScanReport, limit: Int = 5) -> String {
    var rows = disk(ScannerService().getDiskInfo())
    let largest = Double(max(1, report.items.map(\.bytes).max() ?? 1))
    for (tier, title) in Self.groups {
      let items = report.items.filter { $0.tier == tier }
      if items.isEmpty && !report.items.isEmpty { continue }
      let total = report.totals[tier.rawValue]
      rows += [
        "",
        paint(
          pair(title, "\(total?.size ?? "0 B"), \(Self.count(items.count))"),
          tier == .review ? "1;33" : "1"),
      ]
      for item in items.prefix(limit) {
        rows.append(row("  " + item.id, item.size, Double(item.bytes) / largest, item.name))
        if tier != .safe { rows.append(paint(Self.cut("         " + item.reason, width), "2")) }
      }
      let rest = items.dropFirst(limit)
      if !rest.isEmpty {
        rows.append(
          pair(
            "  \(rest.count) more, \(formatBytes(rest.reduce(0){$0+$1.bytes}))",
            "mackit scan --tier \(tier.rawValue) --all"))
      }
    }
    rows += ["", paint("Next", "1"), "  mackit clean          Pick what to remove"]
    if let first = report.items.first { rows.append("  mackit show \(first.id)     See details") }
    rows.append("  mackit clean --safe   Preview safe cleanup")
    return rows.joined(separator: "\n")
  }
}

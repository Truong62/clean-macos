import Foundation

struct CLITerminal {
    var width: Int
    var height: Int
    var color: Bool

    static var current: Self {
        var size = winsize()
        _ = ioctl(1, TIOCGWINSZ, &size)
        return Self(
            width: max(1, min(110, size.ws_col == 0 ? 80 : Int(size.ws_col)) - 3), height: Int(size.ws_row),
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
        var lines = [String]()
        var line = ""
        var used = 0
        for word in Self.safe(text).components(separatedBy: " ") {
            let size = Self.length(word)
            if used > 0 && used + 1 + size > width {
                lines.append(line)
                line = ""
                used = 0
            }
            if used > 0 {
                line += " "
                used += 1
            }
            for c in word {
                let n = Self.cells(c)
                if used + n > width {
                    lines.append(line)
                    line = ""
                    used = 0
                }
                line.append(c)
                used += n
            }
        }
        lines.append(line)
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
        let units = min(8 * n, max(fraction > 0 ? 1 : 0, Int((fraction * Double(8 * n)).rounded())))
        let partial = units % 8
        let used = units / 8
        let tail = partial == 0 ? "" : String(Array("▏▎▍▌▋▊▉")[partial - 1])
        return paint(String(repeating: "█", count: used) + tail, "36")
            + String(repeating: fill, count: n - used - tail.count)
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
                rows.append(row(item.id, item.size, Double(item.bytes) / largest, item.name))
                if tier != .safe {
                    let indent = width >= 75 ? 31 : 26
                    var narrow = self
                    narrow.width = max(1, width - indent)
                    rows += narrow.wrap(item.reason).map { paint(String(repeating: " ", count: indent) + $0, "2") }
                }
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

extension CLITerminal {
    static func indent(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        return Data(("  " + String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\n", with: "\n  ")).utf8)
    }

    static func date(_ date: Date?) -> String {
        guard let date else { return "Unknown" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d MMM yyyy"
        return f.string(from: date)
    }

    func column(_ text: String, _ n: Int, right: Bool = false) -> String {
        let value = Self.cut(text, n)
        let spaces = String(repeating: " ", count: max(0, n - Self.length(value)))
        return right ? spaces + value : value + spaces
    }

    func footer(_ hints: [String]) -> [String] {
        var rows = [String]()
        var length = 0
        for hint in hints {
            let parts = hint.split(separator: " ", maxSplits: 1)
            if length == 0 || length + 3 + hint.count > width {
                rows.append("")
                length = 0
            }
            let gap = length == 0 ? "" : "   "
            rows[rows.count - 1] += gap + paint(String(parts[0]), "36") + paint(" " + String(parts[1]), "2")
            length += gap.count + hint.count
        }
        return rows
    }

    func problem(_ text: String, command: String) -> String {
        let key = CLIRequest.guides[command] == nil ? "" : " " + command
        let parts = text.components(separatedBy: "\n")
        let lines = parts.flatMap { Self.length($0) <= width ? [Self.safe($0)] : wrap($0) }.map { "  " + paint($0, "33") }
        return (lines + ["  Try mackit help" + key]).joined(separator: "\n")
    }

    func fields(_ pairs: [(String, String)]) -> [String] {
        var small = self
        let label = max(15, (pairs.map { $0.0.count }.max() ?? 0) + 2)
        small.width = max(1, width - label)
        return pairs.flatMap { key, value -> [String] in
            small.wrap(value).enumerated().map { i, line in paint(column(i == 0 ? key : "", label), "2") + line }
        }
    }

    func details(_ item: ScanReport.Item, children: [ScanReport.Item.Part], command: String?) -> [String] {
        var lines = [paint(pair(item.name, item.size), "1")]
        let label = Self.groups.first { $0.0 == item.tier }?.1 ?? ""
        lines += wrap(label + ". " + item.reason).map { paint($0, item.tier == .review ? "33" : "2") }
        if !item.description.isEmpty && !item.description.hasPrefix("Inside /") && item.description != item.reason { lines += wrap(item.description) }
        var info = [("Where", Self.shortPath(item.location)), ("Last changed", Self.date(item.changed))]
        if !item.owner.isEmpty && !item.name.contains(item.owner) && !item.path.contains("/" + item.owner + "/") {
            info.append(("Belongs to", item.owner))
        }
        info.append(("If removed", item.tier == .review ? "Goes to the Trash. Empty the Trash to free the space." : item.effect))
        lines += [""] + fields(info)
        if let first = children.first {
            lines += ["", paint("Biggest inside", "1")]
            for child in children {
                lines.append(
                    row("", formatBytes(child.bytes), Double(child.bytes) / Double(max(1, first.bytes)), (child.path as NSString).lastPathComponent))
            }
        }
        if let command {
            let preview = String(command.dropLast(6))
            lines += ["", paint("Remove it", "1")]
            for (call, hint) in [(preview, "look first"), (command, "remove")] {
                if Self.length(command) + 14 > width {
                    lines += wrap(call)
                } else {
                    lines.append("  " + paint(column(call, max(28, Self.length(command) + 2)), "36") + paint(hint, "2"))
                }
            }
        }
        return lines
    }

    func processRow(_ item: ProcessReport.Item?, space: Int = 0) -> String {
        let pid = item.map { String($0.pid) } ?? "PID"
        let cpu = item.map { String(format: "%.1f%%", $0.cpuPercent) } ?? "CPU"
        let memory = item?.memory ?? "Memory"
        let age = item?.runningFor ?? "Running"
        let prefix =
            column(pid, 6, right: true) + "  " + column(cpu, 7, right: true) + "  " + column(memory, 10, right: true) + "  "
            + column(age, 8, right: true) + "  "
        return prefix + Self.cut(item?.name ?? "Task", width - space - prefix.count)
    }

    func processes(_ report: ProcessReport) -> String {
        var lines = [paint("Memory in use  " + report.memory.used + " of " + report.memory.total, "1"), "", paint(processRow(nil), "2")]
        for item in report.items {
            lines.append(processRow(item))
            if !item.concerns.isEmpty {
                let indent = 8
                var narrow = self
                narrow.width = max(1, width - indent)
                lines += narrow.wrap(item.concerns.joined(separator: ", ")).map { paint(String(repeating: " ", count: indent) + $0, "2") }
            }
        }
        return lines.joined(separator: "\n")
    }

    func blocks(_ entries: [CleanReport.Entry], title: String, limit: Int) -> [String] {
        guard !entries.isEmpty else { return [] }
        let total = entries.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
        var lines = ["", paint(pair(title, formatBytes(total) + ", " + Self.count(entries.count)), "1")]
        for item in entries.prefix(limit) {
            lines.append(paint(column(item.size, 11, right: true), "1") + "  " + Self.cut(item.name ?? Self.shortPath(item.path), width - 13))
        }
        if entries.count > limit { lines.append(paint("  \(entries.count-limit) more", "2")) }
        return lines
    }

    func preview(_ report: CleanReport, command: String) -> String {
        let lines =
            [paint("Preview. Nothing was removed.", "1")] + blocks(report.deleted, title: "Gone for good", limit: 10)
            + blocks(report.movedToTrash, title: "To the Trash", limit: 10)
        return (lines + [""] + (Self.length(command) <= width ? [Self.safe(command)] : wrap(command)).map { paint($0, "36") }).joined(separator: "\n")
    }

    func results(_ report: CleanReport, before: String?) -> String {
        var lines = [String]()
        for item in report.deleted + report.movedToTrash {
            lines.append(paint("✓", "36") + column(item.size, 11, right: true) + "  " + Self.cut(item.name ?? item.path, width - 14))
        }
        for item in report.failed {
            lines += wrap("Skipped " + (item.name ?? item.path) + ". " + (item.error ?? "Could not remove it.")).map { paint($0, "33") }
        }
        lines.append("")
        let summary = "Freed " + (report.freed ?? "0 B") + ". " + (before ?? "Unknown") + " free before, " + (report.diskFree ?? "unknown") + " now."
        lines += wrap(summary).map { paint($0, "1") }
        let count = report.movedToTrash.count
        if count > 0 {
            let bytes = report.movedToTrash.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
            lines += wrap(
                Self.count(count) + (count == 1 ? " is" : " are") + " in the Trash. Empty the Trash to free " + formatBytes(bytes) + " more.")
        }
        return lines.joined(separator: "\n")
    }
}

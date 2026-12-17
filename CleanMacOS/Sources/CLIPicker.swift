import Foundation

struct CLIPicker {
    struct Row: Encodable {
        let name: String
        var path = ""
        var reason = ""
        var bytes: Int64 = 0
        var tier: CleanTier = .review
        var type = ""
        var process: ProcessReport.Item?
    }

    let title: String
    let rows: [Row]
    var disk: DiskInfo?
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
        if searching { return search(key) }
        if key == "q" { return .quit }
        if !details.isEmpty { return detailKey(key) }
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
            toggle(list[index])
        case "o" where action != "Stop" && !menu && !list.isEmpty: return .open(list[index])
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

    mutating func detailKey(_ key: String) -> Event {
        if ["left", "esc"].contains(key) {
            details = []
            offset = 0
        } else if ["down", "j", "pgdn"].contains(key) {
            offset = min(details.count - 1, offset + 1)
        } else if ["up", "k", "pgup"].contains(key) {
            offset = max(0, offset - 1)
        } else if key == " " {
            toggle(visible[index])
        } else if key == "o" && action != "Stop" {
            return .open(visible[index])
        }
        return .stay

    }
    mutating func toggle(_ i: Int) {
        if rows[i].tier != .manual && !picked.insert(i).inserted { picked.remove(i) }
    }
    mutating func search(_ key: String) -> Event {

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

    func render(_ t: CLITerminal) -> [String] {
        if confirming { return confirmation(t) }
        let list = visible
        if menu { return menuLines(t, list) }
        if !details.isEmpty {
            let i = list[index]
            let status = rows[i].tier == .manual ? "Cannot pick" : picked.contains(i) ? "Picked" : "Not picked"
            var hints = ["← back", "↑↓ scroll"]
            if rows[i].tier != .manual { hints.append("space pick") }
            if action != "Stop" && rows[i].path.hasPrefix("/") { hints.append("o Finder") }
            return Array(details.dropFirst(offset).prefix(t.height - 3)) + ["", t.paint(status, "1")] + t.footer(hints)
        }
        let sort = byName ? "name" : action == "Stop" ? "CPU" : "size"
        let filter = type.isEmpty ? "All types." : type.capitalized + "."
        let find = searching || !query.isEmpty ? " Find " + query : ""
        let status = "Sorted by " + sort + ". " + (action == "Stop" ? "" : filter) + find
        var lines = [t.paint(t.pair(title, header), "1"), t.paint(CLITerminal.cut(status, t.width), "2")]
        if action == "Stop" { lines.append(t.paint("      " + t.processRow(nil, space: 6), "2")) }
        let footer = footerLines(t, list)
        let capacity = max(1, t.height - lines.count - footer.count)
        if list.isEmpty { lines.append("No matching items. Press / to search again.") } else { lines += body(t, list, capacity) }
        return lines + footer
    }

    func menuLines(_ t: CLITerminal, _ list: [Int]) -> [String] {
        var lines = disk.map { t.disk($0) } ?? [t.paint(title, "1")]
        lines.append("")
        let capacity = max(1, t.height - lines.count - 2)
        let first = max(0, index - capacity + 1)
        for i in first..<min(list.count, first + capacity) {
            let row = rows[list[i]]
            let n = disk == nil ? t.width - 3 : 30
            let name = (i == index ? "> " : "  ") + t.column(row.name, n)
            let compact = [
                "Caches and old files", "Videos and archives", "Include leftover files", "Busy tasks", "Network access", "Manage login apps",
                "Changes so far", "",
            ]
            let reason = disk != nil && t.width < 72 && rows.count == compact.count ? compact[list[i]] : CLITerminal.cut(row.reason, t.width - n - 3)
            lines.append(i == index ? t.paint(t.column(name + " " + reason, t.width), "1;36") : name + " " + t.paint(reason, "2"))
        }
        return lines + [""] + (searching ? [CLITerminal.cut("Find " + query, t.width)] : t.footer(["↑↓ move", "enter open", "q quit"]))
    }

    func confirmation(_ t: CLITerminal) -> [String] {
        let chosen = picked.sorted()
        var lines = [t.paint("Check your choices", "1")]
        if action == "Stop" {
            lines += ["", "Stop these tasks and their child tasks"]
            lines += chosen.prefix(t.height - 8).map { CLITerminal.cut(rows[$0].name, t.width) }
        } else {
            let entries = chosen.map { i in
                CleanReport.Entry(path: rows[i].path, size: formatBytes(rows[i].bytes), error: nil, name: rows[i].name, bytes: rows[i].bytes)
            }
            let trash = entries.indices.filter { rows[chosen[$0]].tier == .review }.map { entries[$0] }
            let gone = entries.indices.filter { rows[chosen[$0]].tier != .review }.map { entries[$0] }
            let password = chosen.contains { rows[$0].tier == .system }
            let room = t.height - 6 - (password ? 1 : 0) - (trash.isEmpty || gone.isEmpty ? 3 : 6)
            let first = max(1, room - min(trash.count, room / 2))
            lines += t.blocks(gone, title: "Gone for good", limit: first)
            if password { lines.append(t.paint("macOS will ask for a password.", "33")) }
            lines += t.blocks(trash, title: "To the Trash", limit: max(1, room - min(gone.count, first)))
        }
        let label =
            action == "Stop" ? "Stop \(chosen.count) " + (chosen.count == 1 ? "task" : "tasks") : action + " " + CLITerminal.count(chosen.count)
        return lines + ["", accept ? "  Go back" : t.paint("> Go back", "1;36"), accept ? t.paint("> " + label, "1;36") : "  " + label, ""]
            + t.footer(["↑↓ choose", "enter confirm", "y " + action.lowercased(), "esc back"])
    }

    func footerLines(_ t: CLITerminal, _ list: [Int]) -> [String] {
        var lines = [""]
        var hints = ["↑↓ move"]
        if !list.isEmpty {
            let row = rows[list[index]]
            let effect = action == "Stop" || row.tier == .manual ? "" : row.tier == .review ? " Goes to the Trash." : " Gone for good."
            let location = CLITerminal.shortPath(row.path)
            let punctuation = row.reason.isEmpty || row.reason.hasSuffix(".") ? "" : "."
            lines.append(t.paint(CLITerminal.cut(row.name, t.width), "1"))
            lines += t.wrap(row.reason + punctuation + effect).prefix(2)
            if row.name != location && !location.isEmpty { lines.append(t.paint(CLITerminal.cut(location, t.width), "2")) }
            if row.tier != .manual { hints.append("space pick") }
            hints.append("→ details")
            if action != "Stop" && row.path.hasPrefix("/") { hints.append("o Finder") }
        }
        let amount = action == "Stop" ? "" : ", " + formatBytes(picked.reduce(0) { $0 + rows[$1].bytes })
        lines += ["", t.paint("\(picked.count) picked" + amount, "1")]
        if searching { return lines + t.footer(["enter done", "esc clear"]) }
        hints += ["/ find", "s sort"]
        if Set(rows.map(\.type)).count > 1 { hints.append("t type") }
        if rows.contains(where: { $0.tier == .safe }) { hints.append("a all safe") }
        if !picked.isEmpty { hints.append("enter next") }
        return lines + t.footer(hints + ["q quit"])
    }

    func body(_ t: CLITerminal, _ list: [Int], _ capacity: Int) -> [String] {
        let largest = Double(max(1, list.map { rows[$0].bytes }.max() ?? 1))
        var lines = [String]()
        var current = 0
        var previous: CleanTier?
        for i in list.indices {
            let id = list[i]
            let row = rows[id]
            if previous != row.tier && action != "Stop" {
                if i > index && lines.count + 3 > capacity { break }
                previous = row.tier
                let label =
                    row.tier == .system
                    ? "macOS asks for a password"
                    : row.tier == .review ? "Check first, goes to the Trash" : row.tier == .safe ? "Safe to remove" : "Cannot pick"
                let group = list.filter { rows[$0].tier == row.tier }
                let amount = formatBytes(group.reduce(0) { $0 + rows[$1].bytes }) + ", " + CLITerminal.count(group.count)
                if capacity > 4 { lines.append("") }
                lines.append(t.paint(t.pair(label, amount), row.tier == .review ? "1;33" : "1"))
            }
            if i == index { current = lines.count }
            let mark = picked.contains(id) ? "[x]" : "[ ]"
            var plain = t
            plain.width -= 5
            plain.color = false
            let text =
                row.process.map { " " + plain.processRow($0, space: 1) }
                ?? plain.row("", formatBytes(row.bytes), Double(row.bytes) / largest, row.name)
            let content = CLITerminal.cut(text, t.width - 5)
            if i == index {
                lines.append(t.paint(t.column("> " + mark + content, t.width), "1;36"))
            } else if row.tier == .manual {
                lines.append(t.paint("  " + mark + content, "2"))
                if action != "Stop" { lines.append(t.paint("      " + CLITerminal.cut(row.reason, t.width - 6), "2")) }
            } else {
                lines.append("  " + t.paint(mark, picked.contains(id) ? "36" : "2") + content)
            }
            if i >= index && lines.count >= capacity { break }
        }
        return Array(lines.dropFirst(max(0, current - capacity + 1)).prefix(capacity))
    }
}

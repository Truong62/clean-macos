import Foundation

extension CLITerminal {
    var interactive: Bool {
        width >= 57 && height >= 15 && isatty(0) == 1 && isatty(1) == 1
            && ProcessInfo.processInfo.environment["TERM"] != "dumb"
    }

    static var interrupted: Int32 = 0

    static func write(_ s: String) { FileHandle.standardOutput.write(Data(s.utf8)) }

    static func key() -> String {
        func byte(_ timeout: Int32) -> UInt8? {
            var fd = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
            guard poll(&fd, 1, timeout) > 0 else { return nil }
            var b: UInt8 = 0
            return read(0, &b, 1) == 1 ? b : 3
        }
        guard let b = byte(120) else { return "" }
        switch b {
        case 3, 4: return "interrupt"
        case 10, 13: return "enter"
        case 127, 8: return "delete"
        case 27:
            guard let c = byte(40), c == 91 || c == 79 else { return "esc" }
            var seq = ""
            while let d = byte(40), seq.count < 10 {
                seq.append(Character(UnicodeScalar(d)))
                if d >= 64 { break }
            }
            return [
                "A": "up", "B": "down", "C": "right", "D": "left", "H": "home", "F": "end", "1~": "home",
                "4~": "end", "5~": "pgup", "6~": "pgdn",
            ][seq] ?? ""
        default:
            var data = [b]
            for _ in 1..<(b < 192 ? 1 : b < 224 ? 2 : b < 240 ? 3 : 4) {
                if let c = byte(40) { data.append(c) }
            }
            return String(decoding: data, as: UTF8.self)
        }
    }

    static func pick(
        _ initial: CLIPicker, details: (Int) -> [String] = { _ in [] },
        open: (Int) throws -> Void = { _ in }
    ) throws -> [Int] {
        var saved = termios()
        guard current.interactive, tcgetattr(0, &saved) == 0 else { return [] }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        interrupted = 0
        let term = signal(SIGTERM) { CLITerminal.interrupted = $0 }
        let interrupt = signal(SIGINT) { CLITerminal.interrupted = $0 }
        defer {
            tcsetattr(0, TCSAFLUSH, &saved)
            write("\u{1b}[?25h\u{1b}[?1049l")
            signal(SIGTERM, term)
            signal(SIGINT, interrupt)
        }
        guard tcsetattr(0, TCSANOW, &raw) == 0 else { throw CLIProblem("Cannot read the keyboard.") }
        write("\u{1b}[?1049h\u{1b}[?25l")
        var picker = initial
        var redraw = true
        var last = current
        while interrupted == 0 {
            let size = current
            guard size.interactive else { return [] }
            if redraw || last.width != size.width || last.height != size.height {
                if !picker.details.isEmpty && last.width != size.width {
                    let lines = details(picker.visible[picker.index])
                    if !lines.isEmpty {
                        picker.details = lines
                        picker.offset = min(picker.offset, lines.count - 1)
                    }
                }
                let frame = picker.render(size).prefix(size.height).map { "  " + $0 + "\u{1b}[K" }.joined(separator: "\r\n")
                write("\u{1b}[?2026h\u{1b}[H" + frame + "\u{1b}[J\u{1b}[?2026l")
                last = size
            }
            let key = key()
            redraw = !key.isEmpty
            if !redraw { continue }
            switch picker.key(key, page: max(1, size.height - 12)) {
            case .quit:
                if key == "interrupt" { interrupted = SIGINT }
                return []
            case .finish: return picker.picked.sorted()
            case .show(let i):
                let row = picker.rows[i]
                let lines = details(i)
                picker.details = lines.isEmpty ? [row.name, row.reason, CLITerminal.shortPath(row.path)].map(CLITerminal.safe) : lines
            case .open(let i): try open(i)
            case .stay: break
            }
        }
        return []
    }
}

extension CleanCLI {
    static func menu(_ progress: CLIProgress) async throws -> Data {
        guard !CLIEnvironment.sandboxed else { throw CleanCLIError.sandbox }
        if !AppViewModel.probeFullDiskAccess() { CLIEnvironment.retryWithAppPermission() }
        let entries = [
            ("Clean up junk", "Caches, old files and leftovers", "clean"),
            ("Find big files", "Videos, archives and other large files", "big"),
            ("Uninstall an app", "With the files it leaves behind", "apps"),
            ("See what slows this Mac down", "Tasks using power or memory", "stop"),
            ("Open ports", "Programs other devices may reach", "ports"),
            ("Things that open at login", "Turn them on or off with mackit startup", "startup"),
            ("History", "What was cleaned and stopped", "history"),
            ("Quit", "", ""),
        ]
        while CLITerminal.current.interactive {
            var menu = CLIPicker(
                "MacKit", entries.map { .init(name: $0.0, reason: $0.1) },
                menu: true)
            menu.disk = ScannerService().getDiskInfo()
            guard let index = try CLITerminal.pick(menu).first, index < entries.count - 1 else { break }
            do {
                let request = try CLIRequest([entries[index].2], interactive: true)
                let data = try await execute(request, progress: progress, readable: true, fromMenu: true)
                progress.finish()
                if CLITerminal.interrupted != 0 { break }
                if data.isEmpty { continue }
                FileHandle.standardOutput.write(CLITerminal.indent(data))
            } catch {
                progress.finish()
                CLITerminal.write(CLITerminal.current.problem(error.localizedDescription, command: entries[index].2))
            }
            CLITerminal.write("\nPress return for the menu.\n")
            if readLine() == nil { break }
        }
        return Data()
    }
}

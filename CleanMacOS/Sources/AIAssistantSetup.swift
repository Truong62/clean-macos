import Foundation

struct AIAssistantSetup {
    enum Step: Int, CaseIterable {
        case connect = 1, access, ask

        var title: String {
            switch self {
            case .connect: "Turn on MacKit for your AI apps"
            case .access: "Let MacKit see your whole disk"
            case .ask: "Ask for the first time"
            }
        }
    }

    static func currentStep(enabled: Bool, hasAccess: Bool, wasUsed: Bool) -> Step? {
        if !enabled { return .connect }
        if !hasAccess { return .access }
        return wasUsed ? nil : .ask
    }

    static let returnKey = "aiAssistant.return"

    static func consumeReturn(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: returnKey) else { return false }
        defaults.removeObject(forKey: returnKey)
        return true
    }

    static let enabledKey = "aiAssistant.enabled"
    static let commandErrorKey = "aiAssistant.commandError"
    static let errorKey = "aiAssistant.error"
    private static let lock = NSLock()

    var home = FileManager.default.homeDirectoryForCurrentUser
    var bundle = Bundle.main.bundleURL
    var files = FileManager.default
    var shared = ["/usr/local/bin", "/opt/homebrew/bin"].map { URL(fileURLWithPath: $0) }

    var applications = URL(fileURLWithPath: "/Applications")

    private func preferred(_ path: String) -> Bool {
        let roots = [applications.path, home.appendingPathComponent("Applications").path]
        return !roots.contains { bundle.path.hasPrefix($0 + "/") } && roots.contains { path.hasPrefix($0 + "/") }
            && owns(path, resource: "mackit") && files.isExecutableFile(atPath: path)
    }

    private var resources: URL { bundle.appendingPathComponent("Contents/Resources") }
    private var wrapper: URL { resources.appendingPathComponent("mackit") }
    private var temporary: Bool { bundle.path.hasPrefix("/Volumes/") || bundle.pathComponents.contains("AppTranslocation") }

    func launch(defaults: UserDefaults = .standard) {
        guard !temporary else { return }
        let local = home.appendingPathComponent(".local/bin")
        var failures: [String] = []
        func install(in folder: URL) {
            do {
                try change([(folder.appendingPathComponent("mackit"), "mackit")], enabled: true)
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        install(in: local)
        if let bin = shared.first(where: { folder in
            var directory: ObjCBool = false
            return files.fileExists(atPath: folder.path, isDirectory: &directory) && directory.boolValue && files.isWritableFile(atPath: folder.path)
        }) {
            install(in: bin)
        }
        let problem = failures.first ?? ""
        if problem != (defaults.string(forKey: Self.commandErrorKey) ?? "") {
            defaults.set(problem, forKey: Self.commandErrorKey)
        }
        update(true, refreshing: true, defaults: defaults)
    }

    var ready: Bool {
        func linked(_ bin: URL) -> Bool {
            guard let path = try? files.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("mackit").path) else { return false }
            return path == wrapper.path || preferred(path)
        }
        if shared.contains(where: linked) { return true }
        guard linked(home.appendingPathComponent(".local/bin")) else { return false }
        return [".zshrc", ".zprofile", ".zshenv", ".bash_profile", ".profile"].contains { name in
            (try? String(contentsOf: home.appendingPathComponent(name), encoding: .utf8))?.contains(".local/bin") == true
        }
    }

    func allowTyping() throws {
        try checkLocation()
        guard let bin = shared.first, files.isExecutableFile(atPath: wrapper.path) else {
            throw Problem(message: "MacKit is missing a file. Please reinstall MacKit.")
        }
        let target = bin.appendingPathComponent("mackit")
        let old = try? files.destinationOfSymbolicLink(atPath: target.path)
        if let old {
            if preferred(old) { return }
            guard owns(old, resource: "mackit") else { throw conflict(target) }
        } else if files.fileExists(atPath: target.path) { throw conflict(target) }
        let quote = CleanerService.shellQuote
        let destination = quote(target.path)
        var script = "/bin/mkdir -p " + quote(bin.path)
        if let old {
            script += " && [ \"$(/usr/bin/readlink " + destination + ")\" = " + quote(old) + " ] && /bin/unlink " + destination
        }
        script += " && /bin/ln -sh " + quote(wrapper.path) + " " + destination
        let result = CommandRunner.run("/usr/bin/osascript", ["-e", "on run argv", "-e",
            "do shell script (item 1 of argv) with administrator privileges", "-e", "end run", script])
        guard result.status == 0, ready else { throw Problem(message: "MacKit couldn’t finish setup. Please try again.") }
    }

    func saveCopy() throws -> URL {
        let downloads = home.appendingPathComponent("Downloads")
        try files.createDirectory(at: downloads, withIntermediateDirectories: true)
        var number = 1
        var target = downloads.appendingPathComponent("mackit-skill")
        while files.fileExists(atPath: target.path) || (try? files.destinationOfSymbolicLink(atPath: target.path)) != nil {
            number += 1
            target = downloads.appendingPathComponent("mackit-skill \(number)")
        }
        try files.copyItem(at: resources.appendingPathComponent("skills/mackit"), to: target)
        return target
    }

    var apps: [String] {
        [(".claude", "Claude Code"), (".codex", "Codex"), (".gemini", "Gemini CLI"), (".copilot", "GitHub Copilot")]
            .compactMap { folder, name in
                var directory: ObjCBool = false
                return files.fileExists(atPath: home.appendingPathComponent(folder).path, isDirectory: &directory) && directory.boolValue ? name : nil
            }
    }

    struct Problem: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func update(_ enabled: Bool, refreshing: Bool = false, defaults: UserDefaults = .standard) {
        Self.lock.withLock {
            if refreshing && !defaults.bool(forKey: Self.enabledKey) { return }
            do {
                try configure(enabled)
                if !refreshing { defaults.set(enabled, forKey: Self.enabledKey) }
                if defaults.object(forKey: Self.errorKey) != nil { defaults.removeObject(forKey: Self.errorKey) }
            } catch {
                defaults.set(error.localizedDescription, forKey: Self.errorKey)
            }
        }
    }

    private func checkLocation() throws {
        if temporary { throw Problem(message: "Move MacKit to the Applications folder first, then turn this on.") }
    }

    func configure(_ enabled: Bool) throws {
        if enabled { try checkLocation() }
        let detected = apps
        var targets: [(URL, String)] = []
        if !enabled || detected.contains("Claude Code") {
            targets.append((home.appendingPathComponent(".claude/skills/mackit"), "skills/mackit"))
        }
        if !enabled || detected.contains(where: { $0 != "Claude Code" }) {
            targets.append((home.appendingPathComponent(".agents/skills/mackit"), "skills/mackit"))
        }
        try change(targets, enabled: enabled)
    }

    private func change(_ targets: [(URL, String)], enabled: Bool) throws {
        var undo: [() throws -> Void] = []
        var current = home
        do {
            for (target, resource) in targets {
                current = target
                let source = resources.appendingPathComponent(resource)
                if enabled {
                    let check = resource == "mackit" ? files.isExecutableFile(atPath: source.path)
                        : files.isReadableFile(atPath: source.appendingPathComponent("SKILL.md").path)
                    guard check else { throw Problem(message: "MacKit is missing a file. Please reinstall MacKit.") }
                }
                if let old = try? files.destinationOfSymbolicLink(atPath: target.path) {
                    if enabled && (old == source.path || (resource == "mackit" && preferred(old))) { continue }
                    guard owns(old, resource: resource) else {
                        if enabled { throw conflict(target) }
                        continue
                    }
                    try files.removeItem(at: target)
                    undo.append { try files.createSymbolicLink(atPath: target.path, withDestinationPath: old) }
                } else if !enabled {
                    continue
                } else if files.fileExists(atPath: target.path) {
                    guard legacy(target, command: resource == "mackit") else { throw conflict(target) }
                    var trash: NSURL?
                    try files.trashItem(at: target, resultingItemURL: &trash)
                    if let saved = trash as URL? { undo.append { try files.moveItem(at: saved, to: target) } }
                }
                if enabled {
                    if !shared.contains(where: { $0.path == target.deletingLastPathComponent().path }) {
                        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    }
                    try files.createSymbolicLink(atPath: target.path, withDestinationPath: source.path)
                    undo.append {
                        if try files.destinationOfSymbolicLink(atPath: target.path) == source.path { try files.removeItem(at: target) }
                    }
                }
            }
        } catch {
            for restore in undo.reversed() { try? restore() }
            throw error as? Problem ?? Problem(message: "MacKit couldn’t change \(current.path). Check that you can edit this folder and try again.")
        }
    }

    private func conflict(_ target: URL) -> Problem {
        Problem(message: "Something else is already at \(target.path). Move it somewhere safe and try again.")
    }

    private func owns(_ path: String, resource: String) -> Bool {
        let suffix = "/Contents/Resources/" + resource
        guard path.hasSuffix(suffix) else { return false }
        let app = URL(fileURLWithPath: String(path.dropLast(suffix.count)))
        return ["MacKit.app", "Clean macOS.app"].contains(app.lastPathComponent)
            || app == bundle || Bundle(url: app)?.bundleIdentifier == "click.ngoctruong.CleanMacOS"
    }

    private func legacy(_ target: URL, command: Bool) -> Bool {
        let file = command ? target : target.appendingPathComponent("SKILL.md")
        guard (try? files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
        return command ? text.contains("CleanMacOS") && text.contains("--cli")
            : text.split(whereSeparator: \.isNewline).contains("name: mackit")
    }
}

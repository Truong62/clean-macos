import Foundation
import Testing
@testable import CleanMacOS

private final class TestFiles: FileManager, @unchecked Sendable {
    override func trashItem(at url: URL, resultingItemURL result: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        let saved = url.appendingPathExtension("trashed")
        try moveItem(at: url, to: saved)
        result?.pointee = saved as NSURL
    }
}

struct AIAssistantTests {
    private func fixture(_ body: (AIAssistantSetup, UserDefaults) throws -> Void) throws {
        let id = UUID().uuidString
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let files = TestFiles()
        let defaults = try #require(UserDefaults(suiteName: id))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? files.removeItem(at: home)
        }
        let app = home.appendingPathComponent("Clean macOS.app")
        let resources = app.appendingPathComponent("Contents/Resources")
        try files.createDirectory(at: resources.appendingPathComponent("skills/mackit"), withIntermediateDirectories: true)
        try Data("name: mackit".utf8).write(to: resources.appendingPathComponent("skills/mackit/SKILL.md"))
        let command = resources.appendingPathComponent("mackit")
        try Data().write(to: command)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let shared = ["local/bin", "brew/bin"].map { home.appendingPathComponent($0) }
        try body(AIAssistantSetup(home: home, bundle: app, files: files, shared: shared, applications: home.appendingPathComponent("System/Applications")), defaults)
    }

    @Test func setupSteps() {
        for access in [false, true] {
            for used in [false, true] {
                #expect(AIAssistantSetup.currentStep(enabled: false, hasAccess: access, wasUsed: used) == .connect)
            }
        }
        #expect(AIAssistantSetup.currentStep(enabled: true, hasAccess: false, wasUsed: false) == .access)
        #expect(AIAssistantSetup.currentStep(enabled: true, hasAccess: false, wasUsed: true) == .access)
        #expect(AIAssistantSetup.currentStep(enabled: true, hasAccess: true, wasUsed: false) == .ask)
        #expect(AIAssistantSetup.currentStep(enabled: true, hasAccess: true, wasUsed: true) == nil)
    }

    @Test func turnOnBeforeDiskAccess() throws {
        try fixture { setup, defaults in
            try setup.files.createDirectory(at: setup.home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
            setup.update(true, defaults: defaults)
            let enabled = defaults.bool(forKey: AIAssistantSetup.enabledKey)
            #expect(AIAssistantSetup.currentStep(enabled: enabled, hasAccess: false, wasUsed: false) == .access)
            #expect(setup.files.fileExists(atPath: setup.home.path + "/.agents/skills/mackit/SKILL.md"))
            #expect(!setup.files.fileExists(atPath: setup.home.path + "/.local/bin/mackit"))
        }
    }

    @Test func useMarker() throws {
        try fixture { setup, _ in
            let file = setup.home.appendingPathComponent("support/last-use")
            #expect(!CleanHistory.wasUsed(file: file, recent: []))
            CleanHistory.recordUse(to: file)
            #expect(CleanHistory.wasUsed(file: file, recent: []))
            let stamp = try String(contentsOf: file, encoding: .utf8)
            #expect(ISO8601DateFormatter().date(from: stamp) != nil)
        }
    }

    @Test func ignoresUnwritableMarker() throws {
        try fixture { setup, _ in
            let file = setup.bundle.appendingPathComponent("Contents/Resources/mackit/last-use")
            CleanHistory.recordUse(to: file)
            #expect(!CleanHistory.wasUsed(file: file, recent: []))
        }
    }

    @Test func returnsOnce() throws {
        try fixture { _, defaults in
            #expect(!AIAssistantSetup.consumeReturn(defaults: defaults))
            defaults.set(true, forKey: AIAssistantSetup.returnKey)
            #expect(AIAssistantSetup.consumeReturn(defaults: defaults))
            #expect(!AIAssistantSetup.consumeReturn(defaults: defaults))
        }
    }

    @Test(arguments: [".claude", ".codex", ".gemini", ".copilot"])
    func detectsAndConnects(_ folder: String) throws {
        try fixture { setup, defaults in
            #expect(setup.apps.isEmpty)
            let names = [".claude": "Claude Code", ".codex": "Codex", ".gemini": "Gemini CLI", ".copilot": "GitHub Copilot"]
            try setup.files.createDirectory(at: setup.home.appendingPathComponent(folder), withIntermediateDirectories: true)
            #expect(setup.apps == [names[folder]!])
            setup.launch(defaults: defaults)
            setup.update(true, defaults: defaults)
            let base = folder == ".claude" ? ".claude" : ".agents"
            let link = setup.home.appendingPathComponent(base + "/skills/mackit")
            #expect(try setup.files.destinationOfSymbolicLink(atPath: link.path).hasSuffix("/Resources/skills/mackit"))
            setup.update(false, defaults: defaults)
            #expect(!setup.files.fileExists(atPath: link.path))
            #expect(setup.files.fileExists(atPath: setup.home.path + "/.local/bin/mackit"))
        }
    }

    @Test(arguments: [0, 1, 2])
    func launchAndMove(_ first: Int) throws {
        try fixture { setup, defaults in
            for folder in setup.shared.dropFirst(first) {
                try setup.files.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let local = setup.home.path + "/.local/bin/mackit"
            setup.launch(defaults: defaults)
            #expect(setup.ready == (first < 2))
            for (i, folder) in setup.shared.enumerated() {
                #expect(setup.files.fileExists(atPath: folder.path + "/mackit") == (i == first))
                #expect(setup.files.fileExists(atPath: folder.path) == (i >= first))
            }
            let before = try setup.files.attributesOfItem(atPath: local)[.systemFileNumber] as? NSNumber
            setup.launch(defaults: defaults)
            #expect(try setup.files.attributesOfItem(atPath: local)[.systemFileNumber] as? NSNumber == before)
            var moved = setup
            moved.bundle = setup.home.appendingPathComponent("MacKit.app")
            try setup.files.moveItem(at: setup.bundle, to: moved.bundle)
            moved.launch(defaults: defaults)
            #expect(try setup.files.destinationOfSymbolicLink(atPath: local).contains("MacKit.app/"))
            #expect(moved.ready == (first < 2))
        }
    }

    @Test(arguments: [false, true])
    func developmentBuildKeepsInstalledCommand(perUser: Bool) throws {
        try fixture { setup, defaults in
            let folder = perUser ? setup.home.appendingPathComponent("Applications") : setup.applications
            var installed = setup
            installed.bundle = folder.appendingPathComponent("MacKit.app")
            try setup.files.createDirectory(at: folder, withIntermediateDirectories: true)
            try setup.files.createDirectory(at: setup.shared[0], withIntermediateDirectories: true)
            try setup.files.copyItem(at: setup.bundle, to: installed.bundle)
            installed.launch(defaults: defaults)
            setup.launch(defaults: defaults)
            #expect(setup.ready)
            let bins = [setup.shared[0], setup.home.appendingPathComponent(".local/bin")]
            for bin in bins {
                #expect(try setup.files.destinationOfSymbolicLink(atPath: bin.path + "/mackit") == installed.bundle.path + "/Contents/Resources/mackit")
            }
            try setup.files.removeItem(at: installed.bundle)
            setup.launch(defaults: defaults)
            for bin in bins {
                #expect(try setup.files.destinationOfSymbolicLink(atPath: bin.path + "/mackit") == setup.bundle.path + "/Contents/Resources/mackit")
            }
        }
    }

    @Test func profilesAndCopies() throws {
        try fixture { setup, defaults in
            setup.launch(defaults: defaults)
            for name in [".zshrc", ".zprofile", ".zshenv", ".bash_profile", ".profile"] {
                let file = setup.home.appendingPathComponent(name)
                #expect(!setup.ready)
                try Data("$HOME/.local/bin".utf8).write(to: file)
                #expect(setup.ready)
                try setup.files.removeItem(at: file)
            }
            let first = try setup.saveCopy()
            let second = try setup.saveCopy()
            #expect(first.lastPathComponent == "mackit-skill")
            #expect(second.lastPathComponent == "mackit-skill 2")
            #expect(setup.files.fileExists(atPath: second.path + "/SKILL.md"))
        }
    }

    @Test func preservesForeignFilesAndRollsBack() throws {
        try fixture { setup, defaults in
            let files = setup.files
            let command = setup.home.appendingPathComponent(".local/bin/mackit")
            let claude = setup.home.appendingPathComponent(".claude/skills/mackit")
            let other = setup.home.appendingPathComponent(".agents/skills/mackit")
            for folder in [command.deletingLastPathComponent(), claude, other.deletingLastPathComponent(), setup.home.appendingPathComponent(".codex")] {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("foreign".utf8).write(to: command)
            try Data("name: mackit".utf8).write(to: claude.appendingPathComponent("SKILL.md"))
            try files.createSymbolicLink(atPath: other.path, withDestinationPath: command.path)
            setup.launch(defaults: defaults)
            #expect(try String(contentsOf: command) == "foreign")
            #expect(defaults.string(forKey: AIAssistantSetup.commandErrorKey)?.contains(command.path) == true)
            setup.update(true, defaults: defaults)
            #expect(defaults.string(forKey: AIAssistantSetup.errorKey)?.contains(other.path) == true)
            #expect(!defaults.bool(forKey: AIAssistantSetup.enabledKey))
            #expect(files.fileExists(atPath: claude.path + "/SKILL.md"))
            #expect(!files.fileExists(atPath: claude.path + ".trashed"))
            try setup.configure(false)
            #expect(try files.destinationOfSymbolicLink(atPath: other.path) == command.path)
            try files.removeItem(at: other)
            try Data("CleanMacOS --cli".utf8).write(to: command)
            setup.launch(defaults: defaults)
            try setup.configure(true)
            #expect(files.fileExists(atPath: command.path + ".trashed"))
            #expect(files.fileExists(atPath: claude.path + ".trashed"))
            #expect(try files.destinationOfSymbolicLink(atPath: other.path).hasSuffix("/skills/mackit"))
        }
    }

    @Test func refreshAndTemporaryLocations() throws {
        try fixture { setup, defaults in
            var moved = setup
            for path in ["/Volumes/Disk/MacKit.app", setup.home.path + "/AppTranslocation/x/MacKit.app"] {
                moved.bundle = URL(fileURLWithPath: path)
                moved.launch(defaults: defaults)
                #expect(!setup.files.fileExists(atPath: setup.home.path + "/.local"))
                #expect(throws: AIAssistantSetup.Problem.self) { try moved.configure(true) }
            }
            try setup.files.createDirectory(at: setup.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
            setup.update(true, defaults: defaults)
            moved.bundle = setup.home.appendingPathComponent("MacKit.app")
            try setup.files.moveItem(at: setup.bundle, to: moved.bundle)
            try setup.files.createDirectory(at: setup.home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
            moved.launch(defaults: defaults)
            for folder in [".claude", ".agents"] {
                #expect(setup.files.fileExists(atPath: setup.home.path + "/" + folder + "/skills/mackit/SKILL.md"))
            }
        }
    }

    @Test func updateAtSameLocationAndFailedRefresh() throws {
        try fixture { setup, defaults in
            let files = setup.files
            try files.createDirectory(at: setup.home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
            setup.update(true, defaults: defaults)
            let old = setup.home.appendingPathComponent("previous.app")
            try files.moveItem(at: setup.bundle, to: old)
            try files.copyItem(at: old, to: setup.bundle)
            let content = Data("updated".utf8)
            try content.write(to: setup.bundle.appendingPathComponent("Contents/Resources/skills/mackit/SKILL.md"))
            setup.launch(defaults: defaults)
            let agents = setup.home.appendingPathComponent(".agents/skills/mackit")
            #expect(try Data(contentsOf: agents.appendingPathComponent("SKILL.md")) == content)
            #expect(files.isExecutableFile(atPath: setup.home.path + "/.local/bin/mackit"))
            try files.createDirectory(at: setup.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
            try files.removeItem(at: agents)
            try content.write(to: agents)
            setup.launch(defaults: defaults)
            #expect(defaults.bool(forKey: AIAssistantSetup.enabledKey))
            #expect(defaults.string(forKey: AIAssistantSetup.errorKey)?.contains(agents.path) == true)
            #expect(!files.fileExists(atPath: setup.home.path + "/.claude/skills/mackit"))
            #expect(try Data(contentsOf: agents) == content)
        }
    }

    @Test func combinedWalkMatchesAllocatedSize() throws {
        try fixture { setup, _ in
            let folder = setup.home.appendingPathComponent("sample")
            let nested = folder.appendingPathComponent("nested/.git")
            try setup.files.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data(count: 32_000).write(to: nested.appendingPathComponent("Cookies"))
            try setup.files.createSymbolicLink(at: folder.appendingPathComponent("alias"), withDestinationURL: nested)
            let result = FolderInspector.measure(folder.path)
            #expect(result.facts.hasGitClone)
            #expect(result.facts.hasSignInData)
            #expect(result.size == ScannerService.calculateDirSize(path: folder.path))
        }
    }

    @Test func historyWithoutUseMarker() throws {
        try fixture { setup, _ in
            let history = setup.home.appendingPathComponent("history")
            let marker = setup.home.appendingPathComponent("last-use")
            for preview in [true, false] {
                let clean = CleanReport(date: .now, isDryRun: preview, deleted: [], movedToTrash: [], failed: [], freed: nil, diskFree: nil)
                try CleanHistory.append(CleanCLI.encode(clean, pretty: false), to: history)
                #expect(CleanHistory.wasUsed(file: marker, recent: CleanHistory.recent(from: history)) == !preview)
            }
        }
    }

    @Test func history() throws {
        try fixture { setup, _ in
            let file = setup.home.appendingPathComponent("history")
            for n in 1...6 {
                let clean = CleanReport(date: .now, isDryRun: false, deleted: [], movedToTrash: [], failed: [], freed: "\(n) MB", diskFree: nil)
                try CleanHistory.append(CleanCLI.encode(clean, pretty: false), to: file)
            }
            try CleanHistory.append(Data([255]), to: file)
            let stop = StopReport(date: .now, isDryRun: false, stopped: [], failed: [.init(pid: 4, name: "Test", error: "failed")])
            try CleanHistory.append(CleanCLI.encode(stop, pretty: false), to: file)
            let rows = CleanHistory.recent(from: file)
            #expect(rows.count == 5)
            #expect(rows.first?.line.contains("Stopped 0 processes, 1 failed") == true)
            #expect(rows.first?.detail.hasSuffix(", 1 couldn’t be stopped") == true)
            #expect(rows.last?.line.contains("freed 3 MB, 0 items") == true)
            let trash = CleanReport(date: .now, isDryRun: false, deleted: [], movedToTrash: [.init(path: "/a", size: "1 B", error: nil)],
                                    failed: [], freed: "0 B", diskFree: nil)
            try CleanHistory.append(CleanCLI.encode(trash, pretty: false), to: file)
            #expect(CleanHistory.recent(from: file).first?.line.hasSuffix("moved to the Trash, 1 item") == true)
        }
    }

    @Test func sandboxAndProcessFailures() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for command in [CleanCommand.scan, .processes, .stop([42], isConfirmed: true), .clean(.safe, isConfirmed: false), .clean(.safe, isConfirmed: true)] {
            await #expect(throws: CleanCLIError.sandbox) {
                try await CleanCLI.perform(command, progress: CLIProgress(terminal: false), readable: false, sandboxed: true, useFile: file)
            }
        }
        #expect(!CleanHistory.wasUsed(file: file, recent: []))
        for status: Int32 in [0, 1] {
            #expect(throws: CleanCLIError.processList) { try ProcessAudit.parseSamples(.init(status: status, output: "", error: "")) }
        }
    }

    @Test func progress() {
        let step = "Checking what is safe to remove"
        #expect(CLIProgress.line(step, count: 120, total: 340, ticks: 82, terminal: true, dumb: false).hasSuffix("⠹ \(step), 120 of 340 (8 s)"))
        #expect(CLIProgress.line(step, count: 0, total: 0, ticks: 0, terminal: true, dumb: true) == step + "\n")
        #expect(CLIProgress.line(step, count: 0, total: 0, ticks: 0, terminal: false, dumb: false).isEmpty)
    }
}

import Foundation
import Testing

@testable import CleanMacOS

struct CLIToolsTests {
    @Test func ageAndOptions() throws {
        let now = Date()
        for age in ["30d", "6m", "1y"] { #expect(try #require(CLIRequest.age(age, now: now)) < now) }
        for input in [
            "big --older 7h", "stop --port 0", "stop 123 --port 999", "apps --sort cpu", "startup off",
            "startup --yes", "uninstall Something --yes",
        ] {
            #expect(throws: CLIProblem.self) { try CLIRequest(input.components(separatedBy: " ")) }
        }
        #expect(try CLIRequest(["stop", "12", "13", "--yes"]).args == ["12", "13"])
        #expect(try CLIRequest(["processes", "--sort", "memory", "--all"])["sort"] == "memory")
    }

    @Test func portProtection() throws {
        let context = ProcessContext(user: "me", ownTree: [4], networkPorts: [:], problem: { _ in nil })
        func process(_ pid: pid_t, _ user: String, _ path: String, parent: pid_t = 1) -> AuditedProcess {
            .init(
                pid: pid, ppid: parent, user: user, cpuPercent: 0, cpuTime: 0, age: 10, memoryBytes: 10,
                command: path, executable: path)
        }
        let samples = [
            process(2, "me", "/System/daemon"), process(3, "other", "/tmp/prog"),
            process(4, "me", "/tmp/own"), process(5, "me", "/tmp/dev"),
        ]
        for pid: pid_t in [2, 3, 4] {
            #expect(throws: CleanCLIError.self) {
                try ProcessAudit.targets([pid], samples: samples, context: context, byPort: true)
            }
        }
        #expect(throws: CleanCLIError.self) {
            try ProcessAudit.targets([5], samples: samples, context: context, byPort: false)
        }
        #expect(try ProcessAudit.targets([5], samples: samples, context: context, byPort: true) == [5])
        #expect(throws: CleanCLIError.self) {
            try ProcessAudit.targets(
                [5], samples: samples + [process(6, "other", "/tmp/prog", parent: 5)], context: context,
                byPort: true)
        }
    }

    @Test func uninstallRefusals() {
        for id in ["com.apple.Mail", "click.ngoctruong.CleanMacOS", "running", "../bad"] {
            let app = InstalledApp(name: "App", bundleID: id, path: "/Applications/App.app")
            #expect(throws: CLIProblem.self) { try UninstallerService.check(app, running: ["running"]) }
        }
    }

    @Test func trashRefusals() {
        for path in ["/Applications/App.app", "/private/tmp/shared"] {
            let row = CLIPicker.Row(name: "file", path: path)
            #expect(throws: CLIProblem.self) {
                try CleanCLI.trashTargets(
                    [row], app: nil, open: [], inspect: { _ in ItemFacts(hasSignInData: true) })
            }
            #expect(throws: CLIProblem.self) {
                try CleanCLI.trashTargets(
                    [row], app: nil, open: [CleanPolicy.normalized(path)], inspect: { _ in ItemFacts() })
            }
        }
    }

    @Test func userTools() throws {
        let context = ProcessContext(user: "me", ownTree: [], networkPorts: [:], problem: { _ in nil })
        let task = AuditedProcess(
            pid: 48022, ppid: 1, user: "me", cpuPercent: 0, cpuTime: 0, age: 10, memoryBytes: 2_000_000_000, command: "nettop",
            executable: "/usr/bin/nettop")
        #expect(try ProcessAudit.targets([48022], samples: [task], context: context, byPort: false) == [48022])
        #expect(ProcessAudit.displayName("/tmp/claude/versions/2.1.330", folder: nil) == "claude 2.1.330")
        #expect(ProcessAudit.displayName("/opt/node", folder: "/work/blogs/packages/functions") == "node in blogs/packages/functions")
    }

    @Test func personalFilesAndSignIns() throws {
        for dir in ["Movies", "Documents", "Desktop", "Downloads", "Pictures"] {
            #expect(CleanCLI.bigRestriction("/Users/me/" + dir + "/film.mov") == nil)
        }
        #expect(CleanCLI.bigRestriction("/Users/me/Downloads/App.app/Contents/file") != nil)
        #expect(CleanCLI.bigRestriction("/Users/me/Downloads/Cookies") != nil)
        #expect(CleanCLI.bigRestriction("/Users/me/Library/Application Support/App/history.sqlite") != nil)
        #expect(CleanCLI.bigRestriction("/Users/me/Library/Group Containers/group.com.apple.screencapture/ScreenRecordings/a.mov") == nil)
        let row = CleanCLI.uninstallRow(
            .init(path: "/tmp/app", name: "app", size: 0, category: .system, description: "app", needsSudo: false),
            facts: ItemFacts(hasSignInData: true))
        #expect(row.tier == .manual)
        #expect(row.reason == "Holds your sign-in for this app. MacKit keeps it.")
    }

    @Test func openReview() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let a = Artifact(path: url.path, name: "Test", size: 0, category: .caches, description: "", needsSudo: false)
        let context = CleanContext(
            home: "/Users/me", userTemp: url.deletingLastPathComponent().path, userCache: "", runningApps: [], now: .now, project: { _ in nil })
        for tier in [CleanTier.safe, .review] {
            let item = CleanItem(artifact: a, verdict: .init(tier: tier, reason: "test"))
            let result = CleanInventory.checked([item], open: [CleanPolicy.normalized(url.path)], context: context)
            #expect(result.0.isEmpty == (tier == .safe))
        }
    }

    @Test func duplicateLabelsAndPreview() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let items = ["one", "two"].map {
            CleanItem(
                artifact: .init(
                    path: home + "/" + $0 + "/assets/node_modules", name: "node_modules", size: 42, category: .developer, description: "",
                    needsSudo: false), verdict: .init(tier: .safe, reason: "test"))
        }
        let scan = ScanReport(items: items, diskFree: nil)
        #expect(scan.items[0].name == "node_modules in one/assets")
        let names = Dictionary(uniqueKeysWithValues: scan.items.map { ($0.path, $0.name) })
        let report = CleanAgent().clean(items, isConfirmed: false, names: names)
        #expect(report.deleted.isEmpty)
        #expect(report.movedToTrash.compactMap(\.name) == scan.items.map(\.name))
        let t = CLITerminal(width: 80, height: 24, color: false)
        #expect(t.list("All", (0..<12).map(String.init)).contains("11"))
        let empty = CleanHistory.recent(from: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        #expect(empty.isEmpty)
    }

    @Test func emptyFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = try CLIRequest(["big", folder.path])
        let command = CLIExecution(r: request, progress: CLIProgress(terminal: false), readable: true, fromMenu: false)
        let data = try await command.big()
        #expect(String(decoding: data, as: UTF8.self).contains("Try mackit big"))
    }

    @Test func refusalExplainsWhy() {
        let context = ProcessContext(user: "me", ownTree: [], networkPorts: [:], problem: { _ in nil })
        do {
            _ = try ProcessAudit.targets([123], samples: [], context: context, byPort: false)
            Issue.record("Expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("123 is no longer listed"))
            #expect(error.localizedDescription.contains("Nothing was stopped"))
        }
    }
}

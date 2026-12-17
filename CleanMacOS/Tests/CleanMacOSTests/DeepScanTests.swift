import Foundation
import Testing
@testable import CleanMacOS

private final class ScanFixture {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath().path
    let fm = FileManager.default
    var home: String { base + "/home" }
    var darwin: String { base + "/darwin" }
    var system: String { base + "/system" }
    var running: Set<String> = []
    var launches: [String: Date] = [:]
    var processes: [String]? = []
    var open: Set<String>? = []
    var now = Date()

    deinit { try? fm.removeItem(atPath: base) }

    func scan() async -> [Artifact] {
        await DeepScan(home: home, darwin: darwin, root: system, now: now, running: running, launches: launches,
                       processes: processes, open: open, privateBytes: { _, _ in 41 }).scan()
    }

    func write(_ path: String, age: Int = 0, data: Data = Data(count: 8192)) throws {
        let folder = (path as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-Double(age) * 86400)], ofItemAtPath: path)
    }

    func link(_ path: String, _ destination: String) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: path, withDestinationPath: destination)
    }
}

struct DeepScanTests {
    @Test func exactCachesAndProtectedStorage() async throws {
        let f = ScanFixture()
        let support = f.home + "/Library/Application Support/"
        let chrome = support + "Google/Chrome"
        for name in CleanPolicy.protectedStorage { try f.write(chrome + "/Default/" + name + "/GPUCache/data") }
        for path in ["Default/GPUCache", "Profile 2/Code Cache", "Profile 2/Cache", "Default/Service Worker/CacheStorage"] {
            try f.write(chrome + "/" + path + "/data")
        }
        for path in ["Unknown/Cache/data", "Ink/Cache/index", "Deep/a/b/c/d/GPUCache/data", "Foo/GPUCache/token.json",
                     "Fake/NotCache/data", "Slack/Cache/Cache_Data/index", "Slack/Code Cache/data", "Slack/Cache2/data",
                     "Other/Cache/index", "Other/Cache/data_0", "Editor/Cache/data", "Editor/Local Storage/data",
                     "Google/GoogleUpdater/crx_cache/data", "Adobe/Common/Media Cache/data", "Adobe/Common/Media Cache Files/data"] {
            try f.write(support + path)
        }
        try f.link(support + "Alias", support + "Slack")
        try f.write(f.home + "/Library/Containers/test/Data/Library/Application Support/Container/GPUCache/data")
        f.running = ["chrome", "google", "adobe"]
        let rows = await f.scan()
        let chromeRow = try #require(rows.first { $0.name == "Chrome caches" })
        #expect(chromeRow.targets.count == 4)
        #expect(chromeRow.scanVerdict?.tier == .review)
        #expect(chromeRow.warning != nil)
        #expect(!chromeRow.requiresSelection)
        #expect(Set(rows.map(\.name)) == ["Chrome caches", "Slack caches", "Other caches", "Editor caches", "Google caches", "Adobe caches", "Container caches"])
        #expect(rows.first { $0.name == "Slack caches" }?.targets.count == 2)
        #expect(rows.first { $0.name == "Google caches" }?.scanVerdict?.tier == .review)
        #expect(rows.first { $0.name == "Adobe caches" }?.targets.count == 2)
        let profile = Artifact(path: chrome, name: "Profile", size: chromeRow.size + 1000, category: .personal, description: "", needsSudo: false, isPersonalData: true)
        let combined = ScannerService.merging([profile], with: [chromeRow])
        #expect(combined.reduce(Int64(0)) { $0 + $1.size } == profile.size)
        #expect(AppViewModel.removingDescendants(from: combined + chromeRow.targets).map(\.path) == [chrome])
    }

    @Test func packagesAndHiddenFolders() async throws {
        let f = ScanFixture()
        for name in [".npm/_npx", ".npm/_logs", ".bun/install/cache", ".nvm/.cache", ".yarn/berry/cache", "Library/pnpm/store",
                     ".one/cache", ".two/Cache", ".three/.cache", ".deep/inside/cache", "other/cache", "Library/iTunes/iPhone Software Updates",
                     "Library/iTunes/iPad Software Updates"] {
            try f.write(f.home + "/" + name + "/file")
        }
        for name in [".cache", ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".config"] { try f.write(f.home + "/" + name + "/cache/file") }
        try f.write(f.home + "/.unsafe/cache/auth.json")
        try f.link(f.home + "/.other/cache", f.home + "/.ssh/cache")
        let rows = await f.scan()
        #expect(rows.count == 11)
        #expect(rows.filter { $0.scanVerdict?.tier == .safe }.count == 6)
        #expect(rows.filter { $0.warning != nil }.count == 5)
        #expect(rows.filter(\.requiresSelection).count == 5)
        #expect(!rows.contains { $0.scanVerdict?.reason == CleanPolicy.unknownReason })
        f.processes = ["node " + f.home + "/.npm/_npx/app/server.js"]
        let active = await f.scan()
        #expect(active.first { $0.path.hasSuffix("/_npx") }?.scanVerdict?.tier == .review)
    }

    @Test func temporaryDownloadsAndPersonalFiles() async throws {
        let f = ScanFixture()
        let temp = f.home + "/Library/Containers/Ink/Data/tmp"
        for name in ["old", "open", "token.json", "new"] { try f.write(temp + "/" + name, age: name == "new" ? 0 : 4) }
        try f.write(temp + "/project/.git/index", age: 5)
        let downloads = f.home + "/Downloads/"
        for ext in ["dmg", "pkg", "iso", "xip", "crdownload", "part", "download", "txt"] {
            try f.write(downloads + "old." + ext, age: 31)
            try f.write(downloads + "new." + ext, age: 6)
        }
        try f.write(downloads + "nested/old.dmg", age: 50)
        try f.write(downloads + "directory.dmg/data", age: 50)
        f.open = [CleanPolicy.normalized(temp + "/open"), CleanPolicy.normalized(downloads + "old.part")]
        let groups = f.home + "/Library/Group Containers/"
        try f.write(groups + "x.ru.keepcoder.Telegram/a/b/postbox/media/photo")
        try f.write(groups + "x.ru.keepcoder.Telegram/a/b/postbox/auth.json")
        try f.write(groups + "unrelated/postbox/media/file")
        try f.write(groups + "group.com.apple.screencapture/ScreenRecordings/movie.mov")
        try f.write(f.home + "/Library/Application Support/com.apple.wallpaper/aerials/videos/video")
        let rows = await f.scan()
        let files = rows.filter { $0.path.hasPrefix(downloads) }
        #expect(files.count == 6)
        #expect(files.allSatisfy { $0.requiresSelection && $0.scanVerdict?.tier == .review && $0.warning != nil })
        let temporary = try #require(rows.first { $0.name == "Temporary files of apps" })
        #expect(temporary.targets.count == 3)
        #expect(temporary.targets.filter { $0.scanVerdict?.tier == .safe }.map(\.name) == ["old"])
        let item = CleanItem(artifact: temporary, verdict: try #require(temporary.scanVerdict), members: temporary.targets)
        let groupsByTier = CleanInventory.grouped([item], in: [])
        #expect(try CleanAgent.choose(.safe, from: groupsByTier).flatMap(\.targets).map(\.name) == ["old"])
        #expect(groupsByTier.first { $0.verdict.tier == .review }?.targets.count == 2)
        #expect(rows.filter { $0.name == "Telegram media" }.map(\.path) == [groups + "x.ru.keepcoder.Telegram/a/b/postbox/media"])
        #expect(rows.contains { $0.name == "Video wallpapers" && $0.warning != nil && $0.requiresSelection })
        #expect(rows.contains { $0.isPersonalData && $0.description == "A screen recording that was never saved" })
    }

    @Test func rotatedLogsAndInstallers() async throws {
        let f = ScanFixture()
        for ext in ["gz", "bz2", "old", "1", "10", "log", "oldest", "1a"] { try f.write(f.system + "/private/var/log/system." + ext) }
        try f.write(f.system + "/private/var/log/folder.old/app.log")
        try f.write(f.system + "/private/var/log/live/task.old")
        try f.write(f.system + "/Library/Logs/Ink/details")
        try f.write(f.system + "/Applications/Install macOS Example.app/Contents/data")
        try f.write(f.system + "/Applications/Other.app/Contents/data")
        let rows = await f.scan()
        #expect(rows.count == 7)
        #expect(rows.filter { $0.needsSudo && $0.scanVerdict?.tier == .system }.count == 6)
        #expect(rows.contains { $0.name == "Install macOS Example.app" && $0.isPersonalData && $0.scanVerdict?.tier == .manual })
    }

    @Test func versionsKeepLinkedNewestAndRunning() async throws {
        let f = ScanFixture()
        let claude = f.home + "/.local/share/claude/versions/"
        let cursor = f.home + "/.local/share/cursor-agent/versions/"
        let codex = f.home + "/.codex/packages/main/"
        for version in ["1", "2", "3", "10"] {
            try f.write(claude + version)
            try f.write(cursor + version + "/cursor-agent")
            try f.write(codex + "releases/" + version + "/bin/codex")
        }
        try f.write(claude + "bundles/4.app/bin/claude")
        try f.link(claude + "4", "bundles/4.app/bin/claude")
        try f.link(claude + "5", "../../../other")
        let missing = await f.scan()
        #expect(missing.isEmpty)
        try f.link(f.home + "/.local/bin/claude", claude + "2")
        try f.link(f.home + "/.local/bin/cursor-agent", cursor + "2/cursor-agent")
        try f.link(codex + "current", "releases/2")
        f.processes = [claude + "3", "node " + cursor + "3/script", codex + "releases/3/bin/codex"]
        let rows = await f.scan()
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.warning != nil && $0.scanVerdict?.tier == .review })
        let targets = rows.flatMap(\.targets)
        #expect(Set(targets.map(\.path)) == [claude + "1", cursor + "1", codex + "releases/1", claude + "bundles/4.app"])
        #expect(targets.compactMap(\.versionLink) == [claude + "4"])
        f.processes = nil
        let unknown = await f.scan()
        #expect(unknown.isEmpty)
    }

    @Test func browserCopiesAndSharedBlocks() async throws {
        let f = ScanFixture()
        let root = f.darwin + "/X/example.code_sign_clone/code_sign_clone."
        func version(_ path: String, _ version: String) throws {
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": version], format: .xml, options: 0)
            try f.write(path + "/Contents/Info.plist", data: plist)
            try f.write(path + "/Contents/data")
        }
        try version(f.system + "/Applications/Example.app", "2")
        for (i, v) in ["1", "1", "2", "3", "4"].enumerated() {
            try version(root + String(i) + "/Example.app.bundle", v)
        }
        try f.write(root + "invalid/not-an-app")
        let recent = await f.scan()
        #expect(recent.isEmpty)
        f.now = Date().addingTimeInterval(4 * 86400)
        f.open = [CleanPolicy.normalized(root + "3")]
        let rows = await f.scan()
        let row = try #require(rows.first)
        #expect(row.scanVerdict?.tier == .safe)
        #expect(row.targets.count == 3)
        #expect(row.targets.allSatisfy { !$0.path.hasSuffix(".4") && !$0.path.hasSuffix(".3") })
        #expect(row.targets.filter { $0.size == 41 }.count == 2)
        f.launches = ["example": Date.distantPast]
        let running = await f.scan()
        #expect(running.isEmpty)
    }

    @Test func shortReportsIncludeFailuresAndNextSteps() {
        let summary = CommandOutput.scan(ScanReport(items: [], diskFree: nil))
        for phrase in ["Safe to remove", "Check first", "Needs an administrator", "Keep or review in MacKit", "mackit clean --safe"] {
            #expect(summary.contains(phrase))
        }
        let preview = CleanReport(date: .now, isDryRun: true, deleted: [.init(path: "mackit:copies/x", size: "1 GB", error: nil, name: "Old Chrome copies")],
                                  movedToTrash: [], failed: [], freed: nil, diskFree: nil)
        #expect(CommandOutput.clean(preview).contains("Old Chrome copies"))
        #expect(!CommandOutput.clean(preview).contains("mackit:"))
        let cleanup = CleanReport(date: .now, isDryRun: false, deleted: [], movedToTrash: [],
                                  failed: [.init(path: "work", size: "1 MB", error: "Busy")], freed: "0 B", diskFree: nil)
        #expect(CommandOutput.clean(cleanup).contains("Busy"))
        let stop = StopReport(date: .now, isDryRun: false, stopped: [], failed: [.init(pid: 123, name: "Example", error: "Still running")])
        #expect(CommandOutput.stop(stop).contains("Still running"))
        let report = ProcessReport(memory: .init(used: "1 GB", total: "8 GB", pressure: "low", swap: "0 B"), items: [])
        #expect(CommandOutput.processes(report).contains("1 GB of 8 GB"))
    }

    @Test func readableOutputIsOnlyForPeople() {
        #expect(CommandOutput.readable(terminal: true, term: "xterm", json: false))
        #expect(!CommandOutput.readable(terminal: true, term: "dumb", json: false))
        #expect(!CommandOutput.readable(terminal: false, term: "xterm", json: false))
        #expect(!CommandOutput.readable(terminal: true, term: "xterm", json: true))
        for group in ["Clean","Files and apps","Speed","More"] {
            #expect(CommandOutput.help.components(separatedBy:"\n").contains(group))
        }
    }
}

import Foundation
import Testing
@testable import CleanMacOS

struct CleanPolicyTests {
    private let home = FileManager.default.homeDirectoryForCurrentUser.path
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let userTemp = "/var/folders/xx/yy/T"
    private let userCache = "/var/folders/xx/yy/C"

    private func tier(_ path: String, command: ReclaimStrategy = .deletePath, needsSudo: Bool = false, isPersonalData: Bool = false,
                      facts: ItemFacts = ItemFacts(), running: Set<String> = [], project: ProjectState? = nil) -> CleanTier {
        let full = path.replacingOccurrences(of: "~", with: home)
        let artifact = Artifact(path: full, name: (full as NSString).lastPathComponent, size: 20_000_000, category: .caches,
                                description: "Test", needsSudo: needsSudo, reclaim: command, isPersonalData: isPersonalData)
        let context = CleanContext(home: home, userTemp: userTemp, userCache: userCache, runningApps: running, now: now) { _ in project }
        return CleanPolicy.verdict(for: artifact, facts: facts, in: context).tier
    }

    private func project(tracked: Bool = false, ignored: Bool = true, idleDays: Double = 45) -> ProjectState {
        ProjectState(hasTrackedFiles: tracked, isIgnored: ignored, lastUsed: now.addingTimeInterval(-idleDays * 86_400))
    }

    private func changed(daysAgo days: Double) -> ItemFacts { ItemFacts(lastChange: now.addingTimeInterval(-days * 86_400)) }

    @Test func personalAdministratorAndUnknownCommandsStayManual() {
        #expect(tier("~/Downloads") == .manual)
        #expect(tier("~/.Trash") == .manual)
        #expect(tier("~/.docker") == .manual)
        #expect(tier("~/Library/Containers/com.docker.docker/Data", isPersonalData: true) == .manual)
        #expect(tier("/var/log", needsSudo: true) == .manual)
        #expect(tier("docker", command: .command(tool: "/usr/local/bin/docker", args: ["system", "prune", "-af"])) == .manual)
        #expect(tier("docker", command: .command(tool: "/usr/local/bin/docker", args: ["builder", "prune", "-af"])) == .manual)
        #expect(tier("brew", command: .command(tool: "/opt/homebrew/bin/brew", args: ["cleanup"])) == .manual)
    }

    @Test func signInDataIsKeptEverywhere() {
        let facts = ItemFacts(hasSignInData: true)
        for path in ["~/Library/Caches/browser-tool", "~/.cache/uv", "\(userCache)/org.tool", "/private/tmp/old", "/Library/Caches/tool"] {
            #expect(tier(path, facts: facts) == .manual)
        }
        #expect(CleanPolicy.isSignInFile("profile/Default/Cookies"))
        #expect(CleanPolicy.isSignInFile("a/Cookies.binarycookies"))
        #expect(!CleanPolicy.isSignInFile("_npx/1/node_modules/cookie/token"))
        #expect(!CleanPolicy.isSignInFile("tokens/readme.md"))
    }

    @Test func onlyIdleUnusedTempEntriesAreSafe() {
        for folder in ["/private/tmp", "/private/var/tmp", userTemp] {
            #expect(tier("\(folder)/build", facts: changed(daysAgo: 3)) == .safe)
            #expect(tier("\(folder)/build", facts: changed(daysAgo: 2.9)) == .review)
        }
        #expect(tier("/private/tmp/a", facts: ItemFacts(hasGitClone: true)) == .manual)
        for facts in [ItemFacts(hasSocket: true), ItemFacts(isUnreadable: true), ItemFacts(isOpen: true), ItemFacts(isOwnedByUser: false)] {
            #expect(tier("/private/tmp/a", facts: facts) == .review)
        }
    }

    @Test func systemFoldersNeedThePasswordWindow() {
        #expect(tier("/Library/Caches/tool", needsSudo: true) == .system)
        #expect(tier("/Library/Logs/DiagnosticReports/a.ips", needsSudo: true) == .system)
    }

    @Test func committedFoldersAreNeverCleaned() {
        for name in ["vendor", "build", "dist", "node_modules"] {
            #expect(tier("~/app/\(name)", project: project(tracked: true)) == .manual)
        }
    }

    @Test func onlyIgnoredRebuildableFoldersOfIdleProjectsAreSafe() {
        #expect(tier("~/app/node_modules", project: project(idleDays: 30)) == .safe)
        #expect(tier("~/app/node_modules", project: project(idleDays: 29)) == .review)
        #expect(tier("~/app/node_modules", project: project(ignored: false)) == .review)
        #expect(tier("~/app/node_modules") == .review)
        #expect(tier("~/app/dist", project: project()) == .review)
        #expect(tier("~/.gradle") == .review)
    }

    @Test func cachesAreSafeUnlessBusyOrListed() {
        #expect(tier("~/Library/Caches/go-build") == .safe)
        #expect(tier("~/.cache/uv") == .safe)
        #expect(tier("~/.cache/own-tool") == .review)
        #expect(tier("~/.cache/huggingface") == .review)
        #expect(tier("\(userCache)/com.apple.metal") == .safe)
        #expect(tier("~/Library/Caches/com.apple.passd") == .review)
        #expect(tier("~/Library/Caches/docker-secrets-engine") == .review)
        #expect(tier("~/Library/Caches/JetBrains") == .review)
        #expect(tier("~/Library/Caches/Google/AndroidStudio2026.1") == .review)
        #expect(tier("~/Library/Caches/com.spotify.client", running: ["com.spotify.client"]) == .review)
        #expect(tier("~/Library/Caches/com.spotify.client", facts: ItemFacts(isOpen: true)) == .review)
        #expect(tier("~/Library/Application Support/Slack/Cache", facts: ItemFacts(chromiumCache: true)) == .safe)
        #expect(tier("~/Library/Application Support/Slack/Cache", facts: ItemFacts(chromiumCache: true), running: ["slack"]) == .review)
        #expect(tier("~/Library/Application Support/Zoom/data") == .review)
    }

    @Test func matchesRunningAppsByIdentifierPartAndTitle() {
        let apps = Set(CleanPolicy.names(ofAppWith: "com.stablyai.orca", title: "Orca"))
        #expect(CleanPolicy.isOwned("com.stablyai.orca.ShipIt", byRunning: apps))
        #expect(CleanPolicy.isOwned("orca-updater", byRunning: apps))
        #expect(!CleanPolicy.isOwned("orcastrator", byRunning: apps))
    }
}

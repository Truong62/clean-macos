import Foundation

enum CleanTier: String, Encodable, CaseIterable {
    case safe, system, review, manual
}

struct CleanVerdict: Equatable {
    let tier: CleanTier
    let reason: String
}

struct ProjectState: Equatable {
    let hasTrackedFiles: Bool
    let isIgnored: Bool
    let lastUsed: Date
}

struct ItemFacts: Equatable {
    var hasSignInData = false
    var hasGitClone = false
    var hasSocket = false
    var isUnreadable = false
    var isOpen = false
    var isOwnedByUser = true
    var lastChange = Date.distantPast
    var chromiumCache = false
    var spareClone = false
    var regularFile = false
}

struct CleanContext {
    let home: String
    let userTemp: String
    let userCache: String
    let runningApps: Set<String>
    let now: Date
    let project: (String) -> ProjectState?
}

enum CleanPolicy {
    static let unknownReason = "Not known to be rebuilt automatically"
    static let runningReason = "The app is running"
    static let projectIdleInterval: TimeInterval = 30 * 86_400
    static let tempIdleInterval: TimeInterval = 3 * 86_400
    static let safeCommands: Set<String> = ["brew cleanup", "docker builder prune -af", "docker image prune -f"]
    static let systemFolders = ["/Library/Caches"]
    static let sharedTempFolders = ["/private/tmp", "/private/var/tmp"]
    static let selfRebuildingFolders: Set<String> = [
        "node_modules", ".next", ".nuxt", ".svelte-kit", ".angular", ".turbo", ".parcel-cache",
        ".sass-cache", ".webpack", ".dart_tool", "__pycache__", ".pytest_cache",
    ]
    static let safeHomeFolders: Set<String> = [
        ".npm/_npx", ".npm/_logs", ".bun/install/cache", ".nvm/.cache", "Library/iTunes/iPhone Software Updates",
        "Library/iTunes/iPad Software Updates", ".npm/_cacache", "go/pkg/mod/cache", ".cargo/registry", ".cargo/git", ".gradle/caches",
        ".gradle/wrapper/dists", ".composer/cache", ".gem/cache", ".nuget/packages",
        "Library/Developer/Xcode/DerivedData", "Library/Developer/CoreSimulator/Caches",
    ]
    static let cacheNames: Set<String> = [
        "Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "GraphiteDawnCache", "GrShaderCache",
        "ShaderCache", "component_crx_cache", "extensions_crx_cache", "crx_cache", "CachedData", "CachedExtensionVSIXs",
        "OptGuideOnDeviceModel", "optimization_guide_model_store"
    ]
    static let protectedStorage: Set<String> = [
        "IndexedDB", "Local Storage", "Session Storage", "Cookies", "Network", "Login Data", "Extensions", "databases", "File System"
    ]

    static func supportOwner(_ relative: String, chromium: Bool) -> String? {
        let parts = relative.components(separatedBy: "/")
        let start: Int
        if parts.starts(with: ["Library", "Application Support"]) {
            start = 2
        } else if parts.starts(with: ["Library", "Containers"]), parts.dropFirst(3).starts(with: ["Data", "Library", "Application Support"]) {
            start = 6
        } else { return nil }
        let sub = parts.dropFirst(start)
        guard (2...5).contains(sub.count), let name = sub.last, protectedStorage.isDisjoint(with: sub) else { return nil }
        if sub.starts(with: ["Adobe", "Common"]), sub.count == 3, ["Media Cache Files", "Media Cache"].contains(name) { return "Adobe" }
        let service = sub.dropLast().last == "Service Worker" && ["CacheStorage", "ScriptCache"].contains(name)
        guard service || cacheNames.contains(name), name != "Cache" || chromium else { return nil }
        if sub.starts(with: ["Google", "Chrome"]) { return "Chrome" }
        if sub.first == "GoogleUpdater" { return "Google" }
        return sub.first
    }

    static func rotated(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return ["gz", "bz2", "old"].contains(ext) || (!ext.isEmpty && ext.allSatisfy { $0.isASCII && $0.isNumber })
    }

    static func oldDownload(_ name: String, age: TimeInterval, open: Bool) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["dmg", "pkg", "iso", "xip"].contains(ext) { return age >= 30 * 86_400 }
        return !open && ["crdownload", "part", "download"].contains(ext) && age >= 7 * 86_400
    }

    static let knownToolCaches: Set<String> = [
        "bun", "ccusage", "deno", "go-build", "node", "node-gyp", "pip", "pkg", "pnpm", "pre-commit", "prisma", "ruff", "turbo",
        "typescript", "uv", "yarn",
    ]
    static let keptHomeFolders: Set<String> = [".Trash", ".docker", "Pictures", "Library/Messages"]
    static let personalHomeFolders = keptHomeFolders.union(
        ScannerService.macOSFixedPaths().filter(\.isPersonalData).map {
            String($0.path.dropFirst(FileManager.default.homeDirectoryForCurrentUser.path.count + 1))
        })
    static let cachesToAskAbout = [
        "jetbrains", "androidstudio", "huggingface", "puppeteer", "ms-playwright", "cypress", "claude-cli-nodejs", "cloudkit", "homebrew",
    ]
    static let accountWords = [
        "account", "auth", "akd", "cloud", "bird", "passd", "wallet", "passkit", "password", "keychain", "security",
        "apple.home", "identity", "nsurlsession", "applemediaservices", "apple.ams", "secret", "credential", "family",
    ]
    static let signInFiles: Set<String> = [
        "cookies", "login data", "cookies.txt", "credentials", "credentials.json", "credentials.db", "access_tokens.db", "auth.json",
        "token", "token.json", "tokens.json", "storagestate.json", ".netrc", ".npmrc", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
    ]
    static let signInExtensions: Set<String> = ["binarycookies", "keychain", "keychain-db"]

    static func isSignInFile(_ relativePath: String) -> Bool {
        let parts = relativePath.lowercased().split(separator: "/").map(String.init)
        guard let name = parts.last, !parts.dropLast().contains("node_modules") else { return false }
        return isSignInName(name)
    }

    static func isSignInName(_ name: String) -> Bool {
        if signInFiles.contains(name) { return true }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return signInExtensions.contains(String(name[name.index(after: dot)...]))
    }

    static func verdict(for artifact: Artifact, facts: ItemFacts, in context: CleanContext) -> CleanVerdict {
        if let command = artifact.reclaim.commandString {
            return safeCommands.contains(command)
                ? .init(tier: .safe, reason: "Removes only outdated downloads and unused build cache")
                : .init(tier: .manual, reason: "Runs a command that cannot be undone")
        }
        let path = normalized(artifact.path)
        let home = normalized(context.home)
        let relative = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : nil
        if artifact.isPersonalData || artifact.category == .personal { return .init(tier: .manual, reason: "Personal data") }
        if facts.hasSignInData { return .init(tier: .manual, reason: "Contains sign-in data") }
        if facts.spareClone && !facts.isOpen {
            return .init(tier: .safe, reason: "An older browser copy that is no longer in use")
        }
        if let relative {
            let parts = relative.components(separatedBy: "/")
            if parts.first == "Downloads", parts.count == 2, facts.regularFile,
               oldDownload(artifact.name, age: context.now.timeIntervalSince(facts.lastChange), open: facts.isOpen) {
                return .init(tier: .review, reason: "An old installer or unfinished download you may still want")
            }
            let personal = personalHomeFolders.contains { relative == $0 || relative.hasPrefix($0 + "/") }
            let profile = relative.hasPrefix("Library/Application Support/Google/Chrome/") || relative.hasPrefix("Library/Application Support/Firefox/")
            if !personal || profile, let owner = supportOwner(relative, chromium: facts.chromiumCache) {
                return cacheVerdict(owner: owner, facts, context)
            }
            if personal
                || relative.hasPrefix("Library/Group Containers/group.com.apple.screencapture/ScreenRecordings/") {
                return .init(tier: .manual, reason: "Personal data")
            }
            if parts.count == 6, parts.starts(with: ["Library", "Containers"]), parts[3...4] == ["Data", "tmp"] {
                return tempVerdict(facts, now: context.now)
            }
        }
        let parent = (path as NSString).deletingLastPathComponent
        if path.hasPrefix("/Library/Logs/DiagnosticReports/") || parent == "/Library/Logs" || (parent == "/var/log" && facts.regularFile && rotated(artifact.name)) {
            return .init(tier: .system, reason: "Old logs, needs the macOS password window")
        }
        if isDirectChild(path, of: sharedTempFolders.map(normalized) + [normalized(context.userTemp)]) {
            return tempVerdict(facts, now: context.now)
        }
        if systemFolders.contains(where: { path.hasPrefix($0 + "/") }) {
            return .init(tier: .system, reason: "System cache, needs the macOS password window")
        }
        if isDirectChild(path, of: [normalized(context.userCache)]) { return cacheVerdict(owner: artifact.name, facts, context) }
        guard let relative, !artifact.needsSudo else { return .init(tier: .manual, reason: "Needs an administrator password") }
        if relative.hasPrefix(".cache/"), !knownToolCaches.contains(artifact.name.lowercased()) {
            return .init(tier: .review, reason: "Unknown tool, may not rebuild its cache")
        }
        if let owner = cacheOwner(relative) { return cacheVerdict(owner: owner, facts, context) }
        if safeHomeFolders.contains(relative) {
            return busyVerdict(facts) ?? .init(tier: .safe, reason: "Cache, downloaded again when needed")
        }
        if ScannerService.patternMap()[artifact.name] != nil { return projectVerdict(for: artifact, in: context) }
        return .init(tier: .review, reason: unknownReason)
    }

    static func normalized(_ path: String) -> String {
        path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    static func isOwned(_ owner: String, byRunning apps: Set<String>) -> Bool {
        let name = owner.lowercased()
        return apps.contains { name == $0 || name.hasPrefix($0 + ".") || name.hasPrefix($0 + "-") || name.hasPrefix($0 + " ") }
    }

    static func names(ofAppWith bundleID: String?, title: String?) -> [String] {
        let id = bundleID?.lowercased() ?? ""
        let words = (title?.lowercased() ?? "").split(separator: " ").map(String.init)
        return ([id, words.joined(separator: " "), words.last ?? ""] + id.split(separator: ".").dropFirst().map(String.init))
            .filter { !$0.isEmpty }
    }

    private static func isDirectChild(_ path: String, of folders: [String]) -> Bool {
        folders.contains((path as NSString).deletingLastPathComponent)
    }

    private static func cacheOwner(_ relative: String) -> String? {
        let parts = relative.split(separator: "/").map(String.init)
        if parts.first == ".cache", parts.count == 2 { return parts[1] }
        guard parts.count >= 3, parts[0] == "Library" else { return nil }
        switch parts[1] {
        case "Caches" where parts.count == 3 || (parts[2] == "Google" && parts.count == 4): return parts[parts.count - 1]
        case "Containers" where (relative + "/").contains("/Data/Library/Caches/"): return parts[2]
        default: return nil
        }
    }

    private static func busyVerdict(_ facts: ItemFacts) -> CleanVerdict? {
        if facts.isOpen || facts.hasSocket { return .init(tier: .review, reason: "In use by a running process") }
        if facts.isUnreadable { return .init(tier: .review, reason: "Could not be checked completely") }
        return nil
    }

    private static func tempVerdict(_ facts: ItemFacts, now: Date) -> CleanVerdict {
        if facts.hasGitClone { return .init(tier: .manual, reason: "Holds a git clone that may have unpushed work") }
        if let busy = busyVerdict(facts) { return busy }
        guard facts.isOwnedByUser else { return .init(tier: .review, reason: "Belongs to another user") }
        guard now.timeIntervalSince(facts.lastChange) >= tempIdleInterval else {
            return .init(tier: .review, reason: "Changed in the last 3 days")
        }
        return .init(tier: .safe, reason: "Temporary, unchanged for 3 days")
    }

    private static func cacheVerdict(owner: String, _ facts: ItemFacts, _ context: CleanContext) -> CleanVerdict {
        let name = owner.lowercased()
        if cachesToAskAbout.contains(where: name.hasPrefix) {
            return .init(tier: .review, reason: "Can hold history or large downloads that do not come back by themselves")
        }
        if accountWords.contains(where: name.contains) {
            return .init(tier: .review, reason: "May belong to an account or iCloud")
        }
        if let busy = busyVerdict(facts) { return busy }
        if isOwned(owner, byRunning: context.runningApps) { return .init(tier: .review, reason: runningReason) }
        return .init(tier: .safe, reason: "Cache, rebuilt by the app")
    }

    private static func projectVerdict(for artifact: Artifact, in context: CleanContext) -> CleanVerdict {
        guard let project = context.project(artifact.path) else { return .init(tier: .review, reason: "Not inside a git project") }
        if project.hasTrackedFiles { return .init(tier: .manual, reason: "Contains files committed to git") }
        guard selfRebuildingFolders.contains(artifact.name), project.isIgnored else {
            return .init(tier: .review, reason: "May hold output that cannot be rebuilt")
        }
        guard context.now.timeIntervalSince(project.lastUsed) >= projectIdleInterval else {
            return .init(tier: .review, reason: "Project used in the last 30 days")
        }
        return .init(tier: .safe, reason: "Rebuilt by the package manager, project idle for 30 days")
    }
}

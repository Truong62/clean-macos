import Foundation
import Testing
@testable import CleanMacOS

struct PolicyCase: Decodable, CustomTestStringConvertible {
    struct App: Decodable { let bundleID, name: String }
    struct Git: Decodable { let hasTrackedFiles, isIgnored: Bool; let idleDays: Double }

    let id, path, kind, expected, why: String
    let bytes: Int64
    let needsAdmin, ownedByUser, isOpen, hasSocket: Bool
    let idleDays: Double
    let runningApps: [App]
    let git: Git?
    let files: [String]
    let spareClone: Bool?
    let processPaths: [String]?

    var testDescription: String { id }
}

enum EvalFile {
    static func load<Cases: Decodable>(_ type: Cases.Type, _ name: String) throws -> Cases {
        let repository = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return try JSONDecoder().decode(type, from: Data(contentsOf: repository.appendingPathComponent("evals/mackit-clean/\(name)")))
    }
}

struct CleanPolicyEvalTests {
    @Test(arguments: try EvalFile.load([PolicyCase].self, "policy-cases.json"))
    func putsEveryCaseInItsTier(_ example: PolicyCase) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let home = "/Users/me"
        let path = example.path.replacingOccurrences(of: "/Users/me", with: home)
        let words = path.split(separator: " ").map(String.init)
        let isCommand = example.kind == "command"
        let artifact = Artifact(path: path, name: (path as NSString).lastPathComponent, size: example.bytes, category: .caches,
                                description: example.why, needsSudo: example.needsAdmin,
                                reclaim: isCommand ? .command(tool: words[0], args: Array(words.dropFirst())) : .deletePath)
        var facts = ItemFacts(hasSignInData: ([""] + example.files).contains { CleanPolicy.isSignInFile("\(artifact.name)/\($0)") },
                              hasGitClone: example.files.contains { ("/" + $0 + "/").contains("/.git/") },
                              hasSocket: example.hasSocket, isOpen: example.isOpen, isOwnedByUser: example.ownedByUser,
                              lastChange: now.addingTimeInterval(-example.idleDays * 86_400))
        facts.spareClone = example.spareClone == true
        facts.regularFile = example.kind == "file"
        facts.chromiumCache = example.files.contains { $0.hasPrefix("Cache_Data/") } || Set(example.files).isSuperset(of: ["index", "data_0"])
        if example.processPaths?.contains(where: { $0.contains(path) }) == true { facts.isOpen = true }
        let apps = example.runningApps.flatMap { CleanPolicy.names(ofAppWith: $0.bundleID, title: $0.name) }
        let project = example.git.map {
            ProjectState(hasTrackedFiles: $0.hasTrackedFiles, isIgnored: $0.isIgnored, lastUsed: now.addingTimeInterval(-$0.idleDays * 86_400))
        }
        let context = CleanContext(home: home, userTemp: "/var/folders/xx/yy/T", userCache: "/var/folders/xx/yy/C",
                                   runningApps: Set(apps), now: now) { _ in project }
        let verdict = CleanPolicy.verdict(for: artifact, facts: facts, in: context)
        #expect(verdict.tier.rawValue == example.expected, "\(example.path): \(verdict.reason) | \(example.why)")
    }
}

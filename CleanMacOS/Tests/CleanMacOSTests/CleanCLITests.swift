import Foundation
import Testing
@testable import CleanMacOS

struct CleanCLITests {
    @Test func parsesOnlyCompleteCommands() throws {
        #expect(try CleanCommand.parse(["scan"]) == .scan)
        #expect(try CleanCommand.parse(["clean", "--system", "--yes"]) == .clean(.system, isConfirmed: true))
        #expect(try CleanCommand.parse(["clean", "--safe"]) == .clean(.safe, isConfirmed: false))
        #expect(try CleanCommand.parse(["clean", "--path", "/a", "--path", "/b", "--yes"]) == .clean(.paths(["/a", "/b"]), isConfirmed: true))
        for broken in [[], ["clean"], ["clean", "--yes"], ["clean", "--path"], ["clean", "--safe", "--path", "/a"],
                       ["clean", "--safe", "--system"], ["clean", "--all"]] {
            #expect(throws: CleanCLIError.usage) { try CleanCommand.parse(broken) }
        }
    }

    @Test func refusesUnknownAndManualPathsAsAWhole() throws {
        let items = [item("/a", .safe), item("/b", .review), item("/c", .manual)]
        #expect(try CleanAgent.choose(.safe, from: items).map(\.artifact.path) == ["/a"])
        #expect(try CleanAgent.choose(.paths(["/a", "/b"]), from: items).map(\.artifact.path) == ["/a", "/b"])
        #expect(throws: CleanCLIError.notInScan(["/etc"])) { try CleanAgent.choose(.paths(["/a", "/etc"]), from: items) }
        #expect(throws: CleanCLIError.manualOnly(["/c"])) { try CleanAgent.choose(.paths(["/a", "/c"]), from: items) }
    }

    @Test func dryRunKeepsFilesAndConfirmationDeletesThem() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clean-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(count: 50_000).write(to: folder.appendingPathComponent("junk.bin"))

        let preview = CleanAgent().clean([item(folder.path, .safe)], isConfirmed: false)
        #expect(preview.isDryRun && preview.movedToTrash.map(\.path) == [folder.path])
        #expect(FileManager.default.fileExists(atPath: folder.path))

        let retained = folder.appendingPathExtension("retained")
        defer { try? FileManager.default.removeItem(at: retained) }
        let cleaner = CleanerService(openPaths: { [] }, trash: { try FileManager.default.moveItem(at: $0, to: retained) })
        let report = CleanAgent(cleaner: cleaner).clean([item(folder.path, .safe)], isConfirmed: true)
        #expect(!report.isDryRun && report.movedToTrash.map(\.path) == [folder.path] && report.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func inspectsFilesInsideAFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clean-facts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = folder.appendingPathComponent("profile/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let plain = FolderInspector.inspect(folder.path)
        #expect(!plain.hasSignInData && !plain.hasGitClone && plain.isOwnedByUser && plain.lastChange > .now.addingTimeInterval(-60))
        try Data("x".utf8).write(to: profile.appendingPathComponent("Cookies"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("clone/.git"), withIntermediateDirectories: true)
        let facts = FolderInspector.inspect(folder.path)
        #expect(facts.hasSignInData && facts.hasGitClone)
    }

    @Test func groupsSmallItemsAndDeletesOnlyTheirMembers() {
        let small = item("/tmp/a", .safe), large = item("/tmp/big", .safe, size: 20_000_000), kept = item("/tmp/c", .review)
        let groups = CleanInventory.grouped([small, large, kept], in: ["/tmp"])
        #expect(groups.map(\.artifact.path) == ["/tmp/big", "/tmp/*"])
        #expect(groups[1].targets.map(\.path) == ["/tmp/a"])
    }

    @Test func historyKeepsOneLinePerRun() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/history.jsonl")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try CleanHistory.append(Data("{}".utf8), to: file)
        try CleanHistory.append(Data("{}".utf8), to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "{}\n{}\n")
    }

    @Test func readsTrackedAndIgnoredFoldersFromGit() throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("clean-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repo) }
        for name in ["vendor", "node_modules"] {
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: repo.appendingPathComponent("\(name)/file"))
        }
        try Data("node_modules\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        for arguments in [["init", "-q"], ["add", "."]] {
            #expect(CommandRunner.run("/usr/bin/git", ["-C", repo.path] + arguments).status == 0)
        }
        let vendor = try #require(GitProject.state(of: repo.appendingPathComponent("vendor").path))
        let modules = try #require(GitProject.state(of: repo.appendingPathComponent("node_modules").path))
        #expect(vendor.hasTrackedFiles && !vendor.isIgnored)
        #expect(!modules.hasTrackedFiles && modules.isIgnored)
        #expect(GitProject.state(of: "/usr/lib/node_modules") == nil)
    }

    private func item(_ path: String, _ tier: CleanTier, size: Int64 = 50_000) -> CleanItem {
        CleanItem(artifact: Artifact(path: path, name: "Item", size: size, category: .caches, description: "Test", needsSudo: false),
                  verdict: CleanVerdict(tier: tier, reason: "Test"))
    }
}

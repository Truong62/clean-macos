import Foundation
import Testing
@testable import CleanMacOS

struct CleanWorktreesTests {
    private func fixture(in folder: String = "main") throws -> (URL, URL, URL) {
        let root = URL(fileURLWithPath: CleanerService.canonicalSystemPath(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path))
        let main = root.appendingPathComponent(folder)
        let tree = root.appendingPathComponent("feature")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        func git(_ arguments: [String]) throws {
            let result = CommandRunner.run("/usr/bin/git", ["-C", main.path] + arguments)
            #expect(result.status == 0, "\(result.error)")
        }
        try git(["init", "-b", "main"])
        try Data(".env\n".utf8).write(to: main.appendingPathComponent(".gitignore"))
        try git(["add", ".gitignore"])
        try git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "initial"])
        try git(["worktree", "add", "-b", "feature", tree.path])
        try git(["config", "branch.feature.remote", "."])
        try git(["config", "branch.feature.merge", "refs/heads/main"])
        return (root, main, tree)
    }

    @Test func findsProjectsDeepInTheFolderAndSkipsLibrary() throws {
        let (root, _, tree) = try fixture(in: "one/two/three/four/main")
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<4_000 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Library/\(index)"), withIntermediateDirectories: true)
        }
        #expect(CleanWorktrees.scan(roots: [root.path], openPaths: []).contains { $0.path == tree.path })
    }

    @Test func listsClaudeProjectsAndKeepsRecentOrBusyOnes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, age) in [("old", 3.0 * 86_400), ("recent", 60.0)] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let session = folder.appendingPathComponent("a.jsonl")
            try Data("{\"type\":\"summary\"}\n{\"cwd\":\"/nowhere/\(name)-app\",\"type\":\"user\"}\n".utf8).write(to: session)
            for path in [session.path, folder.path] {
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: path)
            }
        }
        let projects = ClaudeProjects.scan(root: CleanerService.canonicalSystemPath(root.path), openPaths: [])
        let old = try #require(projects.first { $0.folder == "/nowhere/old-app" })
        #expect(old.artifact.name == "old-app" && old.blockedReason == nil && old.detail.contains("no longer exists"))
        #expect(projects.first { $0.folder == "/nowhere/recent-app" }?.blockedReason != nil)
        #expect(ClaudeProjects.scan(root: CleanerService.canonicalSystemPath(root.path), openPaths: [old.artifact.path])
            .first { $0.id == old.id }?.blockedReason != nil)
        #expect(ClaudeProjects.scan(root: CleanerService.canonicalSystemPath(root.path), openPaths: nil).allSatisfy { $0.blockedReason != nil })
    }

    @Test func registeredCleanUpstreamWorktreeRequiresSelection() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let candidates = CleanWorktrees.scan(roots: [main.path], openPaths: [])
        let item = try #require(candidates.first { $0.path == tree.path })
        #expect(item.blockedReason == nil)
        #expect(item.artifact.requiresSelection)
        #expect(!candidates.contains { $0.path == main.path })
    }

    @Test func ignoredEnvironmentAndDirtyChangesAreProtected() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("secret".utf8).write(to: tree.appendingPathComponent(".env"))
        let ignored = try #require(CleanWorktrees.scan(roots: [main.path], openPaths: []).first)
        #expect(ignored.blockedReason?.contains("ignored") == true)
        try FileManager.default.removeItem(at: tree.appendingPathComponent(".env"))
        try Data("new".utf8).write(to: tree.appendingPathComponent("untracked.txt"))
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason != nil)
    }

    @Test func activityUnknownAndAgentDirectoriesAreAlwaysRetained() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: nil).first?.blockedReason != nil)
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: [tree.path]).first?.blockedReason != nil)
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: [main.path]).first?.blockedReason?.contains("main repository") == true)
        #expect(CleanWorktrees.isSessionManaged("/Users/test/.orca/worktrees/project"))
        #expect(CleanWorktrees.isSessionManaged("/Users/test/.codex/worktrees/a/project"))
    }

    @Test func standardTemporaryAliasIsAcceptedButCustomSymlinksAreRejected() throws {
        let (root, main, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(CleanManagedPaths.isPlain(main.path.replacingOccurrences(of: "/private/var/", with: "/var/")))
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: main)
        #expect(!CleanManagedPaths.isPlain(link.path))
    }

    @Test func removalRechecksIgnoredDataAndNeverCallsTrashWhenChanged() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let candidate = try #require(CleanWorktrees.scan(roots: [main.path], openPaths: []).first)
        try Data("secret".utf8).write(to: tree.appendingPathComponent(".env"))
        let result = CleanWorktrees.remove(candidate, openPaths: { [] }) { _ in
            Issue.record("Changed worktree must remain intact")
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(!result.success)
        #expect(FileManager.default.fileExists(atPath: tree.path))
    }

    @Test func unpushedCommitAndGitLockAreRetained() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let commit = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "not upstream"])
        #expect(commit.status == 0)
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason?.contains("unpushed") == true)
        let candidate = try #require(CleanWorktrees.scan(roots: [main.path], openPaths: []).first)
        try Data().write(to: URL(fileURLWithPath: candidate.metadata.path + "/index.lock"))
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason?.contains("lock") == true)
    }

    @Test func assumeUnchangedAndDetachedHeadsAreProtected() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let update = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "update-index", "--assume-unchanged", ".gitignore"])
        #expect(update.status == 0)
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason?.contains("hidden") == true)
        _ = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "update-index", "--no-assume-unchanged", ".gitignore"])
        _ = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "checkout", "--detach"])
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason != nil)
    }

    @Test func successfulRemovalMovesRegistrationAfterTreeAndPreservesBranch() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let candidate = try #require(CleanWorktrees.scan(roots: [main.path], openPaths: []).first)
        var moved: [String] = []
        let result = CleanWorktrees.remove(candidate, openPaths: { [] }) { artifact in
            moved.append(artifact.path)
            let destination = root.appendingPathComponent("trash-" + UUID().uuidString)
            try? FileManager.default.moveItem(atPath: artifact.path, toPath: destination.path)
            return CleanResult(deleted: [], totalFreed: 0, failCount: 0, okCount: 1)
        }
        #expect(result.success)
        #expect(moved == [tree.path, candidate.metadata.path])
        #expect(CommandRunner.run("/usr/bin/git", ["-C", main.path, "show-ref", "--verify", "refs/heads/feature"]).status == 0)
    }

    @Test func customFilterAndDefaultBranchesAreProtected() throws {
        let (root, main, tree) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "config", "filter.custom.clean", "false"])
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason?.contains("custom Git") == true)
        _ = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "config", "--unset", "filter.custom.clean"])
        _ = CommandRunner.run("/usr/bin/git", ["-C", tree.path, "branch", "-m", "master"])
        #expect(CleanWorktrees.scan(roots: [main.path], openPaths: []).first?.blockedReason?.contains("default") == true)
    }
}

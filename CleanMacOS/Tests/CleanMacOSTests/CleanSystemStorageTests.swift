import Foundation
import Testing
@testable import CleanMacOS

private final class StorageRunner: CommandRunning, @unchecked Sendable {
    var calls: [[String]] = []
    var answers: [CommandResult]
    init(_ answers: [CommandResult]) { self.answers = answers }
    func run(_ path: String, _ arguments: [String]) -> CommandResult {
        calls.append([path] + arguments)
        return answers.isEmpty ? CommandResult(status: 1, output: "", error: "Unexpected call") : answers.removeFirst()
    }
}

struct CleanSystemStorageTests {
    private func ok(_ text: String) -> CommandResult { CommandResult(status: 0, output: text, error: "") }
    private let oldID = "7341B63B-D54A-4973-8795-F56481098D10"
    private let newID = "AA41B63B-D54A-4973-8795-F56481098D10"
    private var snapshot: CleanSystemItem {
        CleanSystemItem(kind: .snapshot, identifier: oldID, name: "com.apple.TimeMachine.2026-12-10-120000.local", detail: "XID 1 on startup Data volume")
    }
    private var mounted: CommandResult { ok("/dev/disk3s5 on /System/Volumes/Data (apfs)") }
    private func inventory(includeOld: Bool = true, purgeable: Bool = true) -> CommandResult {
        var entries: [[String: Any]] = [["SnapshotUUID": newID, "SnapshotXID": 2, "Purgeable": true, "SnapshotName": "com.apple.TimeMachine.2026-12-11-120000.local"]]
        if includeOld { entries.append(["SnapshotUUID": oldID, "SnapshotXID": 1, "Purgeable": purgeable, "SnapshotName": snapshot.name]) }
        let data = try! PropertyListSerialization.data(fromPropertyList: ["Snapshots": entries], format: .xml, options: 0)
        return ok(String(decoding: data, as: UTF8.self))
    }

    @Test func snapshotRejectsActiveBackupWithoutMutation() {
        let runner = StorageRunner([ok("Copying")])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: runner).remove(snapshot) }
        #expect(runner.calls.count == 1)
    }

    @Test func snapshotRequiresPresenceAndVerifiesDisappearance() throws {
        let runner = StorageRunner([ok("BackupNotRunning"), inventory(), mounted, ok(""), inventory(includeOld: false)])
        try CleanSystemStorage(runner: runner).remove(snapshot)
        #expect(runner.calls[3] == ["/usr/sbin/diskutil", "apfs", "deleteSnapshot", "/System/Volumes/Data", "-uuid", oldID, "-wait"])
        #expect(runner.calls.count == 5)
    }

    @Test func successfulExitWithSnapshotStillPresentIsFailure() {
        let runner = StorageRunner([ok("BackupNotRunning"), inventory(), mounted, ok(""), inventory()])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: runner).remove(snapshot) }
    }

    @Test func snapshotRejectsUnknownBackupStateAndInjection() {
        let runner = StorageRunner([ok("")])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: runner).remove(snapshot) }
        let invalid = CleanSystemItem(kind: .snapshot, identifier: "--help", name: "", detail: "")
        let untouched = StorageRunner([])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: untouched).remove(invalid) }
        #expect(untouched.calls.isEmpty)
    }

    @Test func snapshotRetainsNewestNonpurgeableAndMounted() {
        let newest = CleanSystemItem(kind: .snapshot, identifier: newID, name: "com.apple.TimeMachine.2026-12-11-120000.local", detail: "XID 2 on startup Data volume")
        for (item, list, mounts) in [(newest, inventory(), mounted), (snapshot, inventory(purgeable: false), mounted),
                                     (snapshot, inventory(), ok(snapshot.name + "@/dev/disk3s5 on /Volumes/Backup (apfs)"))] {
            let runner = StorageRunner([ok("BackupNotRunning"), list, mounts])
            #expect(throws: (any Error).self) { try CleanSystemStorage(runner: runner).remove(item) }
            #expect(!runner.calls.contains { $0.contains("deleteSnapshot") })
        }
    }

    @Test func malformedPostcheckDoesNotCountAsRemoval() {
        let runner = StorageRunner([ok("BackupNotRunning"), inventory(), mounted, ok(""), ok("garbage")])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: runner).remove(snapshot) }
    }

    @Test func simulatorRejectsBootedDevice() {
        let uuid = "7341B63B-D54A-4973-8795-F56481098D10"
        let item = CleanSystemItem(kind: .simulator, identifier: uuid, name: "Phone", detail: "runtime")
        let runner = StorageRunner([ok("{\"devices\":{\"runtime\":[{\"udid\":\"\(uuid)\",\"name\":\"Phone\",\"state\":\"Booted\"}]}}")])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: runner).remove(item) }
        #expect(runner.calls.count == 1)
    }

    @Test func simulatorRemovalIsVerified() throws {
        let uuid = "7341B63B-D54A-4973-8795-F56481098D10"
        let item = CleanSystemItem(kind: .simulator, identifier: uuid, name: "Phone", detail: "runtime")
        let runner = StorageRunner([ok("{\"devices\":{\"runtime\":[{\"udid\":\"\(uuid)\",\"name\":\"Phone\",\"state\":\"Shutdown\"}]}}"), ok(""), ok("{\"devices\":{}}")])
        try CleanSystemStorage(runner: runner).remove(item)
        #expect(runner.calls[1] == ["/usr/bin/xcrun", "simctl", "delete", uuid])
    }
    @Test func runtimeRefusesBootedDeviceAndVerifiesSuccessfulRemoval() throws {
        let uuid = "7341B63B-D54A-4973-8795-F56481098D10"
        let runtime = CleanSystemItem(kind: .runtime, identifier: uuid, name: "com.apple.CoreSimulator.SimRuntime.iOS-26-0", detail: "23A1")
        let list = ok("{\"\(uuid)\":{\"deletable\":true,\"kind\":\"Patchable Cryptex Disk Image\",\"runtimeIdentifier\":\"\(runtime.name)\",\"build\":\"23A1\",\"state\":\"Ready\"}}")
        let busyDevices = ok("{\"devices\":{\"runtime\":[{\"udid\":\"\(uuid)\",\"name\":\"Phone\",\"state\":\"Booted\"}]}}")
        let blocked = StorageRunner([list, busyDevices])
        #expect(throws: (any Error).self) { try CleanSystemStorage(runner: blocked).remove(runtime) }
        #expect(!blocked.calls.contains { $0.contains("delete") })
        let runner = StorageRunner([list, ok("{\"devices\":{}}"), CommandResult(status: 1, output: "", error: ""), ok(""), ok("{}")])
        try CleanSystemStorage(runner: runner).remove(runtime)
        #expect(runner.calls[3] == ["/usr/bin/xcrun", "simctl", "runtime", "delete", uuid])
    }

    @Test func metalRetainsAmbiguousDownloadsAndRequiresAssetGone() throws {
        let path = "/System/Library/AssetsV2/com_apple_MobileAsset_MetalToolchain/fixture.asset/AssetData"
        let item = CleanSystemItem(kind: .metal, identifier: "metalToolchain", name: "Metal Toolchain", detail: "17A1 | " + path)
        let installed = ok("{\"status\":\"installed\",\"assetPath\":\"\(path)\",\"buildVersion\":\"17A1\"}")
        let idle = CommandResult(status: 1, output: "", error: "")
        let ambiguousRunner = StorageRunner([idle, installed])
        let ambiguous = CleanSystemStorage(runner: ambiguousRunner, onlyMetalAsset: { _ in false }, metalAssetExists: { _ in true })
        #expect(throws: (any Error).self) { try ambiguous.remove(item) }
        #expect(!ambiguousRunner.calls.contains { $0.contains("-deleteComponent") })
        for exists in [true, false] {
            let runner = StorageRunner([idle, installed, ok(""), ok("{\"status\":\"not installed\"}")])
            let storage = CleanSystemStorage(runner: runner, onlyMetalAsset: { _ in true }, metalAssetExists: { _ in exists })
            if exists { #expect(throws: (any Error).self) { try storage.remove(item) } }
            else { try storage.remove(item) }
        }
    }

}

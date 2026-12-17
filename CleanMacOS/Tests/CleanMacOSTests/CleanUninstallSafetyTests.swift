import Foundation
import Testing
@testable import CleanMacOS

struct CleanUninstallSafetyTests {
    @Test func failedBundleRemovalRetainsAllSupportData() {
        let app = InstalledApp(name: "Example", bundleID: "com.example.app", path: "/fixture/Example.app")
        let bundle = Artifact(path: app.path, name: "Example", size: 1, category: .system, description: "", needsSudo: false)
        let data = Artifact(path: "/fixture/data", name: "data", size: 1, category: .system, description: "", needsSudo: false)
        let result = CleanUninstallSafety.remove(app: app, selected: [bundle, data], installed: { [app] }, running: { _ in false })
        #expect(result.okCount == 0)
        #expect(result.deleted.count == 2)
        #expect(result.deleted.allSatisfy { !$0.success })
    }

    @Test func runningAppAndUnknownOwnerInventoryRefuseBeforeTrash() {
        let app = InstalledApp(name: "Example", bundleID: "com.example.app", path: "/fixture/Example.app")
        let bundle = Artifact(path: app.path, name: "Example", size: 1, category: .system, description: "", needsSudo: false)
        #expect(CleanUninstallSafety.remove(app: app, selected: [bundle], installed: { [app] }, running: { _ in true }).failCount == 1)
        #expect(CleanUninstallSafety.remove(app: app, selected: [bundle], installed: { nil }, running: { _ in false }).failCount == 1)
    }

    @Test func sharedOwnerAndGroupContainerAreNeverExclusive() {
        let app = InstalledApp(name: "Example", bundleID: "com.example.app", path: "/Applications/Example.app")
        let other = InstalledApp(name: "Example", bundleID: "com.example.other", path: "/Applications/Other.app")
        let home = "/fixture/home"
        #expect(!CleanUninstallSafety.exclusivelyOwned(home + "/Library/Application Support/Example", by: app, installed: [other], home: home))
        #expect(!CleanUninstallSafety.exclusivelyOwned(home + "/Library/Application Support/Example", by: app, installed: [], home: home))
        #expect(!CleanUninstallSafety.exclusivelyOwned(home + "/Library/Group Containers/TEAM.com.example.app", by: app, installed: [], home: home))
        #expect(!CleanUninstallSafety.exclusivelyOwned(home + "/Documents", by: app, installed: [], home: home))
        #expect(CleanUninstallSafety.exclusivelyOwned(home + "/Library/Caches/com.example.app", by: app, installed: [other], home: home))
    }
    @Test func ownerInventoryIncludesAppleAppsAndRefusesMalformedBundles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Example.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = app.appendingPathComponent("Info.plist")
        let valid = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.apple.example"], format: .xml, options: 0)
        try valid.write(to: plist)
        let service = UninstallerService()
        #expect(service.installedAppsSnapshot(directories: [root.path])?.map(\.bundleID) == ["com.apple.example"])
        try Data("invalid plist".utf8).write(to: plist)
        #expect(service.installedAppsSnapshot(directories: [root.path]) == nil)
        try FileManager.default.removeItem(at: plist)
        #expect(service.installedAppsSnapshot(directories: [root.path]) == nil)
    }

    @Test func ownerInventoryRefusesSymlinkedAppMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Example.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let external = root.appendingPathComponent("external.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example"], format: .xml, options: 0)
        try data.write(to: external)
        try FileManager.default.createSymbolicLink(at: app.appendingPathComponent("Info.plist"), withDestinationURL: external)
        #expect(UninstallerService().installedAppsSnapshot(directories: [root.path]) == nil)
    }

    @Test func incompleteOwnershipInventoryAllowsBundleButRetainsLeftovers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundlePath = root.appendingPathComponent("Example.app")
        try FileManager.default.createDirectory(at: bundlePath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("app".utf8).write(to: bundlePath.appendingPathComponent("executable"))
        let dataPath = root.appendingPathComponent("support")
        try Data("retained".utf8).write(to: dataPath)
        let app = InstalledApp(name: "Example", bundleID: "com.example.app", path: bundlePath.path)
        let bundle = Artifact(path: app.path, name: "Example", size: 3, category: .system, description: "", needsSudo: false)
        let data = Artifact(path: dataPath.path, name: "support", size: 8, category: .system, description: "", needsSudo: false)
        let cleaner = CleanerService(openPaths: { [] }, trash: {
            try FileManager.default.moveItem(at: $0, to: root.appendingPathComponent("trashed-bundle"))
        })
        let result = CleanUninstallSafety.remove(app: app, selected: [bundle, data], cleaner: cleaner, installed: { nil }, running: { _ in false })
        #expect(result.okCount == 1 && result.failCount == 1)
        #expect(result.deleted.first?.path == app.path && result.deleted.first?.success == true)
        #expect(!FileManager.default.fileExists(atPath: app.path))
        #expect(FileManager.default.fileExists(atPath: data.path))
    }

}

import AppKit
import Foundation

enum CleanUninstallSafety {
    static func remove(app: InstalledApp, selected: [Artifact], cleaner: CleanerService = CleanerService(),
                       installed: () -> [InstalledApp]? = { UninstallerService().installedAppsSnapshot() },
                       running: (InstalledApp) -> Bool = { app in
                           NSWorkspace.shared.runningApplications.contains {
                               $0.bundleIdentifier == app.bundleID || $0.bundleURL?.path == app.path
                           }
                       }) -> CleanResult {
        func refused(_ artifact: Artifact, _ reason: String) -> DeleteResult {
            DeleteResult(path: artifact.path, name: artifact.name, size: artifact.size, freedBytes: 0, success: false, error: reason)
        }
        func report(_ results: [DeleteResult]) -> CleanResult {
            CleanResult(deleted: results, totalFreed: results.reduce(0) { $0 + $1.freedBytes },
                        failCount: results.filter { !$0.success }.count, okCount: results.filter(\.success).count)
        }
        guard !running(app) else {
            return report(selected.map { refused($0, "The app is running; its files are retained") })
        }
        guard !app.bundleID.hasPrefix("com.apple."), let bundle = selected.first(where: { $0.path == app.path }) else {
            return report(selected.map { refused($0, "Select the application bundle first; support data is retained") })
        }
        var results = cleaner.moveToTrash([bundle]).deleted
        let leftovers = selected.filter { $0.path != app.path }
        guard results.first?.success == true else {
            return report(results + leftovers.map { refused($0, "The application was not removed; its support data is retained") })
        }
        for artifact in leftovers {
            let facts = FolderInspector.inspect(artifact.path)
            guard !facts.hasSignInData, !facts.hasGitClone, !facts.hasSocket, !facts.isUnreadable,
                  facts.isOwnedByUser, !running(app), let owners = installed(),
                  CleanSourceIdentity.capture(app.path) == nil,
                  !owners.contains(where: { $0.path == app.path }),
                  exclusivelyOwned(artifact.path, by: app, installed: owners) else {
                results.append(refused(artifact, "Shared, unknown or newly active app data is retained"))
                continue
            }
            results += cleaner.moveToTrash([artifact]).deleted
        }
        return report(results)
    }

    static func exclusivelyOwned(_ path: String, by app: InstalledApp, installed: [InstalledApp],
                                 home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        let library = home + "/Library/"
        let id = app.bundleID
        let ids = ["Application Support/", "Caches/", "Containers/", "HTTPStorages/", "WebKit/", "Logs/"].map { library + $0 + id }
            + [library + "Preferences/" + id + ".plist", library + "Cookies/" + id + ".binarycookies",
               library + "LaunchAgents/" + id + ".plist", library + "Saved Application State/" + id + ".savedState"]
        if ids.contains(path) { return !installed.contains { $0.bundleID == id } }
        return false
    }
}

import Foundation
import Darwin

struct InstalledApp: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let bundleID: String
    let path: String

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: InstalledApp, rhs: InstalledApp) -> Bool { lhs.id == rhs.id }
}

final class UninstallerService: Sendable {

    private static let appDirectories = ["/Applications", "/Applications/Utilities"]

    func installedApps() -> [InstalledApp] {
        let fm = FileManager.default
        var dirs = Self.appDirectories
        dirs.append(fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path)

        var apps: [InstalledApp] = []
        var seenPaths = Set<String>()

        for dir in dirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") && !entry.hasPrefix(".") {
                let path = (dir as NSString).appendingPathComponent(entry)
                guard !seenPaths.contains(path),
                      let bundle = Bundle(path: path),
                      let bundleID = bundle.bundleIdentifier,
                      !bundleID.hasPrefix("com.apple.")
                else { continue }

                seenPaths.insert(path)
                let name = (entry as NSString).deletingPathExtension
                apps.append(InstalledApp(name: name, bundleID: bundleID, path: path))
            }
        }

        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func installedAppsSnapshot(directories: [String]? = nil) -> [InstalledApp]? {
        let fm = FileManager.default
        let roots = directories ?? Self.appDirectories + [fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
                                                         "/System/Applications", "/System/Applications/Utilities"]
        var apps: [InstalledApp] = []
        for directory in roots {
            var status = stat()
            if lstat(directory, &status) != 0 {
                guard errno == ENOENT else { return nil }
                continue
            }
            guard status.st_mode & S_IFMT == S_IFDIR,
                  let names = try? fm.contentsOfDirectory(atPath: directory) else { return nil }
            for name in names {
                let path = (directory as NSString).appendingPathComponent(name)
                guard lstat(path, &status) == 0 else { return nil }
                if !name.lowercased().hasSuffix(".app") {
                    var isDirectory: ObjCBool = false
                    fm.fileExists(atPath: path, isDirectory: &isDirectory)
                    if isDirectory.boolValue, !roots.contains(path) { return nil }
                    continue
                }
                guard status.st_mode & S_IFMT == S_IFDIR else { return nil }
                let plist = path + "/Contents/Info.plist"
                guard CleanerService.componentsAreSafe(CleanerService.canonicalSystemPath(plist)),
                      lstat(plist, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
                      let data = try? Data(contentsOf: URL(fileURLWithPath: plist)),
                      let values = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                      let identifier = values["CFBundleIdentifier"] as? String, !identifier.isEmpty else { return nil }
                apps.append(InstalledApp(name: (name as NSString).deletingPathExtension, bundleID: identifier, path: path))
            }
        }
        return apps
    }

    func leftovers(for app: InstalledApp) -> [Artifact] {
        let fm = FileManager.default
        let lib = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
        let id = app.bundleID
        let name = app.name

        let candidates: [(String, String)] = [
            (app.path, "Application bundle"),
            ("\(lib)/Application Support/\(id)", "Application support data"),
            ("\(lib)/Application Support/\(name)", "Application support data"),
            ("\(lib)/Caches/\(id)", "Cache"),
            ("\(lib)/Caches/\(name)", "Cache"),
            ("\(lib)/Preferences/\(id).plist", "Preferences"),
            ("\(lib)/Containers/\(id)", "Sandbox container"),
            ("\(lib)/Saved Application State/\(id).savedState", "Saved window state"),
            ("\(lib)/HTTPStorages/\(id)", "HTTP storage"),
            ("\(lib)/WebKit/\(id)", "WebKit data"),
            ("\(lib)/Cookies/\(id).binarycookies", "Cookies"),
            ("\(lib)/Logs/\(id)", "Logs"),
            ("\(lib)/Logs/\(name)", "Logs"),
            ("\(lib)/LaunchAgents/\(id).plist", "Launch agent"),
        ]

        var artifacts: [Artifact] = []
        var seen = Set<String>()
        for (path, desc) in candidates {
            guard !seen.contains(path) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            seen.insert(path)

            let size = isDir.boolValue
                ? ScannerService.calculateDirSize(path: path)
                : ScannerService.physicalSize(path: path)

            artifacts.append(Artifact(
                path: path,
                name: (path as NSString).lastPathComponent,
                size: size,
                category: .system,
                description: desc,
                needsSudo: false,
                scanVerdict: CleanVerdict(tier: .review, reason: "Review app data before moving it to Trash"),
                requiresSelection: true
            ))
        }

        return artifacts.sorted { $0.size > $1.size }
    }
}

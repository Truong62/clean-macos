import SwiftUI

@MainActor
final class AppViewModel: ObservableObject {
    @Published var artifacts: [Artifact] = []
    @Published var selectedArtifacts: Set<Artifact.ID> = []
    @Published var isScanning = false
    @Published var isCleaning = false
    @Published var scanPath: String
    @Published var diskInfo: DiskInfo?
    @Published var snapshots: [Snapshot] = []
    @Published var selectedCategory: ArtifactCategory? = nil
    @Published var statusMessage = "Ready"
    @Published var searchText = ""
    @Published var sortBySize = true
    @Published var showCleanConfirmation = false
    @Published var lastCleanResult: CleanResult?
    @Published var showResults = false
    @Published var scanStartedAt: Date?

    @AppStorage("minFileSize") var minFileSizeMB = 1
    @AppStorage("skipHidden") var skipHidden = true
    @AppStorage("confirmBeforeClean") var confirmBeforeClean = true
    @AppStorage("showMenuBar") var showMenuBar = true
    @AppStorage("menuBarShowCPU") var menuBarShowCPU = true
    @Published var hasFullDiskAccess = false { didSet { resumeScanIfAllowed() } }
    @Published var skipPermissionCheck = false { didSet { resumeScanIfAllowed() } }
    @Published var isAskingPermission = false { didSet { if !isAskingPermission { pendingWork = nil } } }

    private var scanID = UUID()
    private let scanner = ScannerService()
    private let cleaner: CleanerService
    private let probeAccess: () -> Bool
    private var pendingWork: (() async -> Void)?

    static let grantedVersionKey = "permission.grantedVersion"

    var needsPermission: Bool {
        !hasFullDiskAccess && !skipPermissionCheck
    }

    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    var permissionLostAfterUpdate: Bool {
        let granted = UserDefaults.standard.string(forKey: Self.grantedVersionKey)
        return granted != nil && granted != appVersion
    }

    init(probeAccess: @escaping () -> Bool = AppViewModel.probeFullDiskAccess, cleaner: CleanerService = CleanerService()) {
        self.cleaner = cleaner
        self.probeAccess = probeAccess
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        scanPath = home
        refreshDiskInfo()
        checkPermission()
    }

    func checkPermission(probed: Bool? = nil) {
        let isGranted = probed ?? probeAccess()
        if isGranted { UserDefaults.standard.set(appVersion, forKey: Self.grantedVersionKey) }
        hasFullDiskAccess = isGranted
    }

    nonisolated static func probeFullDiskAccess() -> Bool {
        let fm = FileManager.default
        let protectedFolders = ["Library/Safari", "Library/Cookies", "Library/Messages"].map { fm.homeDirectoryForCurrentUser.appendingPathComponent($0).path }
        guard let folder = protectedFolders.first(where: { fm.fileExists(atPath: $0) }) else { return true }
        return (try? fm.contentsOfDirectory(atPath: folder)) != nil
    }

    func withFullDiskAccess(_ work: @escaping () async -> Void) async {
        isAskingPermission = false
        checkPermission()
        guard needsPermission else { return await work() }
        pendingWork = work
        isAskingPermission = true
    }

    private func resumeScanIfAllowed() {
        guard isAskingPermission, !needsPermission, let work = pendingWork else { return }
        isAskingPermission = false
        Task { await work() }
    }

    // MARK: - Computed

    var filteredArtifacts: [Artifact] {
        var list = artifacts
        if let cat = selectedCategory {
            list = list.filter { $0.category == cat }
        }
        if !searchText.isEmpty {
            let q = searchText.lowercased()
            list = list.filter {
                $0.name.lowercased().contains(q) ||
                $0.path.lowercased().contains(q) ||
                $0.description.lowercased().contains(q)
            }
        }
        return list
    }

    var totalCleanableSize: Int64 {
        artifacts.reduce(0) { $0 + $1.size }
    }

    var selectedSize: Int64 {
        let selected = allArtifacts.filter { selectedArtifacts.contains($0.id) }
        return Self.removingDescendants(from: selected).reduce(0) { $0 + $1.size + $1.separatelyListedBytes }
    }

    var categoryCounts: [(ArtifactCategory, Int, Int64)] {
        var counts: [ArtifactCategory: (Int, Int64)] = [:]
        for a in artifacts {
            let existing = counts[a.category] ?? (0, 0)
            counts[a.category] = (existing.0 + 1, existing.1 + a.size)
        }
        return ArtifactCategory.allCases.compactMap { cat in
            guard let (count, size) = counts[cat] else { return nil }
            return (cat, count, size)
        }.sorted { $0.2 > $1.2 }
    }

    var canClean: Bool {
        !selectedArtifacts.isEmpty && !isCleaning && !isScanning
    }

    var cleanConfirmationMessage: String {
        let rows = allArtifacts.filter { selectedArtifacts.contains($0.id) }
        let selected = Self.removingDescendants(from: rows)
        var lines = ["Reclaim \(rows.count) \(rows.count == 1 ? "item" : "items"), about \(formatBytes(selectedSize))."]

        let commands = selected.compactMap { $0.reclaim.commandString }
        if !commands.isEmpty {
            lines.append("Will run: " + commands.joined(separator: ", "))
        }

        let personal = selected.filter(\.isPersonalData)
        if !personal.isEmpty {
            lines.append("⚠️ Includes PERSONAL DATA: \(personal.map(\.name).joined(separator: ", ")). This is your own data, not junk.")
        }

        if selected.contains(where: \.needsSudo) {
            lines.append("System items require a verified management action. Unsupported administrator deletion is refused.")
        }

        for warning in rows.compactMap({ row in row.warning.map { row.name + ": " + $0 } }) {
            lines.append("⚠️ " + warning)
        }

        lines.append("Files move to Trash after a fresh safety check. Trash still uses disk space. System-managed actions may be permanent and are reviewed separately.")
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Actions

    func scan() async {
        await withFullDiskAccess { [weak self] in await self?.scanNow() }
    }

    private func scanNow() async {
        let id = UUID()
        scanID = id
        isScanning = true
        scanStartedAt = .now
        statusMessage = "Scanning..."
        selectedArtifacts.removeAll()

        do {
            let (found, _, _) = try await scanner.scan(rootPath: scanPath, skipHidden: skipHidden, onInitialResults: { [weak self] found, info, snaps in
                await self?.showInitialScan(found, info: info, snapshots: snaps, id: id)
            })
            guard scanID == id else { return }
            let minBytes = Int64(minFileSizeMB) * 1_048_576
            artifacts = found.filter { $0.size >= minBytes }
            if !isCleaning {
                statusMessage = "Found \(artifacts.count) items (\(formatBytes(totalCleanableSize)) cleanable)"
            }
        } catch {
            guard scanID == id else { return }
            statusMessage = "Scan failed: \(error.localizedDescription)"
        }

        isScanning = false
    }

    private func showInitialScan(_ found: [Artifact], info: DiskInfo?, snapshots: [Snapshot], id: UUID) {
        guard scanID == id else { return }
        let minBytes = Int64(minFileSizeMB) * 1_048_576
        artifacts = found.filter { $0.size >= minBytes }
        diskInfo = info
        self.snapshots = snapshots
        isScanning = false
        statusMessage = "Found \(artifacts.count) items. Checking for more files…"
    }

    func requestClean() {
        guard canClean else { return }
        let selected = allArtifacts.filter { selectedArtifacts.contains($0.id) }
        if confirmBeforeClean || selected.contains(where: { $0.scanVerdict?.tier != .safe || $0.requiresSelection || $0.isPersonalData || $0.reclaim.isCommand }) {
            showCleanConfirmation = true
        } else {
            Task { await clean() }
        }
    }

    func clean() async {
        guard !isCleaning, !isScanning else { return }
        let selected = Self.removingDescendants(
            from: allArtifacts.filter { selectedArtifacts.contains($0.id) }
        )
        let nonSudo = selected.filter { !$0.needsSudo }
        let sudo = selected.filter { $0.needsSudo }

        guard !nonSudo.isEmpty || !sudo.isEmpty else {
            statusMessage = "No items selected"
            return
        }

        scanID = UUID()
        isCleaning = true
        statusMessage = selected.count == 1 ? "Cleaning 1 item..." : "Cleaning \(selected.count) items..."
        let freeBefore = scanner.getDiskInfo()?.free

        var allDeleted: [DeleteResult] = []
        var totalFreed: Int64 = 0
        var okCount = 0
        var failCount = 0
        var retryArtifacts: [Artifact] = []

        if !nonSudo.isEmpty {
            let r = await Task.detached { [cleaner] in cleaner.reclaim(nonSudo) }.value
            allDeleted += r.deleted; totalFreed += r.totalFreed; okCount += r.okCount; failCount += r.failCount
            retryArtifacts += r.retryArtifacts
        }
        if !sudo.isEmpty {
            statusMessage = "Authorizing system cleanup..."
            let r = await Task.detached { [cleaner] in cleaner.deletePrivileged(sudo) }.value
            allDeleted += r.deleted; totalFreed += r.totalFreed; okCount += r.okCount; failCount += r.failCount
        }

        let freeAfter = scanner.getDiskInfo()?.free
        artifacts = await refreshedArtifacts(after: allDeleted)
        selectedArtifacts.removeAll()

        refreshDiskInfo()
        let realFreed = Self.freeSpaceDelta(before: freeBefore, after: freeAfter)
        let result = CleanResult(
            deleted: allDeleted,
            totalFreed: totalFreed,
            failCount: failCount,
            okCount: okCount,
            realFreed: realFreed,
            retryArtifacts: retryArtifacts
        )
        lastCleanResult = result
        showResults = true

        let moved = formatBytes(result.totalMovedToTrash)
        let items = okCount == 1 ? "1 item" : "\(okCount) items"
        if failCount > 0 {
            statusMessage = "Moved \(items) to Trash (\(moved)); \(failCount) kept or failed"
        } else {
            statusMessage = "Moved \(items) to Trash (\(moved)). Trash still uses disk space."
        }

        isCleaning = false
    }

    func retryFailedAsAdministrator() async {
        guard let retryArtifacts = lastCleanResult?.retryArtifacts, !retryArtifacts.isEmpty else { return }
        isCleaning = true
        statusMessage = "Authorizing failed items..."
        let freeBefore = scanner.getDiskInfo()?.free
        let result = await Task.detached { [cleaner] in
            cleaner.deletePrivileged(retryArtifacts)
        }.value
        let freeAfter = scanner.getDiskInfo()?.free
        artifacts = await refreshedArtifacts(after: result.deleted)
        refreshDiskInfo()
        let finalResult = CleanResult(
            deleted: result.deleted,
            totalFreed: result.totalFreed,
            failCount: result.failCount,
            okCount: result.okCount,
            realFreed: Self.freeSpaceDelta(before: freeBefore, after: freeAfter)
        )
        lastCleanResult = finalResult
        statusMessage = result.failCount == 0
            ? "Administrator retry cleaned \(result.okCount) items"
            : "Administrator retry: \(result.okCount) cleaned, \(result.failCount) failed"
        isCleaning = false
    }

    func deleteSnapshot(_ snapshot: Snapshot) async {
        statusMessage = "Deleting snapshot \(snapshot.date)..."
        do {
            try await Task.detached { [scanner] in try scanner.deleteSnapshot(date: snapshot.date) }.value
            snapshots.removeAll { $0.date == snapshot.date }
            refreshDiskInfo()
            statusMessage = "Snapshot deleted"
        } catch {
            statusMessage = "Failed: \(error.localizedDescription)"
        }
    }

    func selectAll() {
        let ids = filteredArtifacts.filter { item in
            !item.needsSudo && !item.isPersonalData && !item.requiresSelection
                && item.targets.allSatisfy { $0.scanVerdict?.tier == .safe && !$0.requiresSelection && !$0.isPersonalData && !$0.reclaim.isCommand }
        }.map(\.id)
        selectedArtifacts.formUnion(ids)
    }

    func deselectAll() {
        selectedArtifacts.removeAll()
    }

    func toggleSelection(_ artifact: Artifact) {
        if selectedArtifacts.contains(artifact.id) {
            selectedArtifacts.remove(artifact.id)
        } else {
            selectedArtifacts.insert(artifact.id)
        }
    }

    func refreshDiskInfo() {
        diskInfo = scanner.getDiskInfo()
    }

    nonisolated static func removingDescendants(from artifacts: [Artifact]) -> [Artifact] {
        let sorted = artifacts.flatMap(\.targets).sorted { $0.path.count < $1.path.count }
        var result: [Artifact] = []
        for artifact in sorted {
            let path = (artifact.path as NSString).standardizingPath
            let isDescendant = result.contains { parent in
                let parentPath = (parent.path as NSString).standardizingPath
                return path == parentPath || path.hasPrefix(parentPath + "/")
            }
            if !isDescendant { result.append(artifact) }
        }
        return result
    }

    private var allArtifacts: [Artifact] {
        Self.flattened(artifacts)
    }

    nonisolated static func flattened(_ artifacts: [Artifact]) -> [Artifact] {
        artifacts.flatMap { [$0] + flattened($0.children ?? []) }
    }

    private func refreshedArtifacts(after results: [DeleteResult]) async -> [Artifact] {
        let current = artifacts
        return await Task.detached { [scanner] in
            func gone(_ path: String) -> Bool {
                results.contains { $0.success && (path == $0.path || path.hasPrefix($0.path + "/")) }
            }
            let remaining = current.compactMap { artifact -> Artifact? in
                if artifact.isGroup {
                    let children = artifact.targets.filter { !gone($0.path) }
                    return DeepScan.group(children, name: artifact.name, key: String(artifact.path.dropFirst("mackit:".count)), detail: artifact.description)
                }
                if gone(artifact.path) { return nil }
                if artifact.reclaim == .deletePath, results.contains(where: { $0.path == artifact.path || $0.path.hasPrefix(artifact.path + "/") }) {
                    return scanner.remeasure(artifact) ?? artifact
                }
                return artifact
            }
            return ScannerService.merging(remaining.filter { $0.scanVerdict == nil }, with: remaining.filter { $0.scanVerdict != nil })
        }.value
    }

    nonisolated private static func freeSpaceDelta(before: UInt64?, after: UInt64?) -> Int64 {
        guard let before, let after, after > before else { return 0 }
        return Int64(min(after - before, UInt64(Int64.max)))
    }
}

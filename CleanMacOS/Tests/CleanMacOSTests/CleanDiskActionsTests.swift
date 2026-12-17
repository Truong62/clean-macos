import Foundation
import Testing
@testable import CleanMacOS

@MainActor
struct CleanDiskActionsTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("clean-disk-\(UUID())", isDirectory: true)

    private func folder(_ name: String) throws -> String {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(count: 50_000).write(to: url.appendingPathComponent("blob.bin"))
        return url.path
    }

    @Test func selectAllSkipsPersonalAndSystemItemsAndCleanRemovesOnlyTheSelection() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let build = Artifact(path: try folder("dist"), name: "dist", size: 50_000, category: .developer, description: "", needsSudo: false, scanVerdict: .init(tier: .safe, reason: "Fixture"))
        let photos = Artifact(path: try folder("Photos"), name: "Photos", size: 50_000, category: .personal, description: "",
                              needsSudo: false, isPersonalData: true)
        let logs = Artifact(path: try folder("logs"), name: "logs", size: 50_000, category: .system, description: "", needsSudo: true)
        let destination = root.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let cleaner = CleanerService(openPaths: { [] }, trash: { source in
            try FileManager.default.moveItem(at: source, to: destination.appendingPathComponent(source.lastPathComponent))
        })
        let vm = AppViewModel(probeAccess: { true }, cleaner: cleaner)
        vm.artifacts = [build, photos, logs]

        vm.selectAll()
        #expect(vm.selectedArtifacts == [build.id])
        #expect(vm.canClean)
        vm.toggleSelection(photos)
        #expect(vm.selectedArtifacts == [build.id, photos.id])
        vm.deselectAll()
        #expect(vm.selectedArtifacts.isEmpty && !vm.canClean)

        vm.toggleSelection(build)
        vm.artifacts[0].scanVerdict = .init(tier: .review, reason: "Explicit fixture selection")
        await vm.clean()
        #expect(!FileManager.default.fileExists(atPath: build.path))
        #expect(FileManager.default.fileExists(atPath: photos.path))
        #expect(vm.showResults)
        #expect(vm.lastCleanResult?.okCount == 1)
        #expect(vm.artifacts.map(\.name) == ["Photos", "logs"])
        #expect(vm.selectedArtifacts.isEmpty)
    }

    @Test func confirmationCountsRowsAndShowsEachWarningOnce() throws {
        let caches = (1...3).map { Artifact(path: "/x/\($0)", name: "Cache", size: 1, category: .caches, description: "", needsSudo: false, warning: "The app is running", scanVerdict: .init(tier: .safe, reason: "Fixture")) }
        let slack = try #require(DeepScan.group(caches, name: "Slack caches", key: "cache/Slack", detail: ""))
        let media = Artifact(path: "/x/media", name: "Telegram media", size: 1, category: .media, description: "", needsSudo: false, requiresSelection: true)
        let vm = AppViewModel()
        vm.artifacts = [slack, media]
        vm.selectAll()
        #expect(vm.selectedArtifacts == [slack.id])
        let message = vm.cleanConfirmationMessage
        #expect(message.contains("Reclaim 1 item,"))
        #expect(message.components(separatedBy: "The app is running").count == 2)
        #expect(message.contains("Slack caches: The app is running"))
    }

    @Test func selectAllKeepsReviewAndUnknownItemsUnselected() {
        let safe = Artifact(path: "/fixture/cache", name: "Cache", size: 1, category: .caches, description: "", needsSudo: false,
                            scanVerdict: .init(tier: .safe, reason: "Rebuildable"))
        let review = Artifact(path: "/fixture/model", name: "Model", size: 1, category: .developer, description: "", needsSudo: false,
                              scanVerdict: .init(tier: .review, reason: "Review model"))
        let unknown = Artifact(path: "/fixture/data", name: "Data", size: 1, category: .developer, description: "", needsSudo: false)
        let vm = AppViewModel(probeAccess: { true })
        vm.artifacts = [safe, review, unknown]
        vm.selectAll()
        #expect(vm.selectedArtifacts == [safe.id])
    }

    @Test func reviewAlwaysRequiresConfirmationEvenWhenPreferenceIsOff() {
        let item = Artifact(path: "/fixture/model", name: "Model", size: 1, category: .developer, description: "", needsSudo: false,
                            scanVerdict: .init(tier: .review, reason: "Review model"))
        let vm = AppViewModel(probeAccess: { true })
        let previous = vm.confirmBeforeClean
        defer { vm.confirmBeforeClean = previous }
        vm.confirmBeforeClean = false
        vm.artifacts = [item]
        vm.selectedArtifacts = [item.id]
        vm.requestClean()
        #expect(vm.showCleanConfirmation)
    }

    @Test func scanningAMissingFolderReportsTheError() async {
        let vm = AppViewModel(probeAccess: { true })
        vm.scanPath = missingFolder
        await vm.scan()
        #expect(vm.statusMessage == missingFolderError)
        #expect(!vm.isScanning)
    }

    @Test func asksForFullDiskAccessOnlyWhenAScanStarts() async {
        var isGranted = false
        let vm = AppViewModel(probeAccess: { isGranted })
        vm.scanPath = missingFolder
        #expect(!vm.isAskingPermission)
        await vm.scan()
        #expect(vm.isAskingPermission && !vm.isScanning && vm.statusMessage == "Ready")
        isGranted = true
        vm.checkPermission()
        #expect(!vm.isAskingPermission)
        await waitForScan(vm)
        #expect(vm.statusMessage == missingFolderError)
    }

    @Test func skippingTheRequestRunsALimitedScan() async {
        let vm = AppViewModel(probeAccess: { false })
        vm.scanPath = missingFolder
        await vm.scan()
        vm.skipPermissionCheck = true
        #expect(!vm.isAskingPermission)
        await waitForScan(vm)
        #expect(vm.statusMessage == missingFolderError)
    }

    @Test func cancellingDropsThePendingScan() async {
        var isGranted = false
        var runs = 0
        let vm = AppViewModel(probeAccess: { isGranted })
        await vm.withFullDiskAccess { runs += 1 }
        #expect(vm.isAskingPermission && runs == 0)
        vm.isAskingPermission = false
        isGranted = true
        vm.checkPermission()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(runs == 0)
        await vm.withFullDiskAccess { runs += 1 }
        #expect(runs == 1 && !vm.isAskingPermission)
    }

    private let missingFolder = "/definitely/not/here"
    private var missingFolderError: String { "Scan failed: Path is not a directory: \(missingFolder)" }

    private func waitForScan(_ vm: AppViewModel) async {
        for _ in 0..<200 where vm.statusMessage != missingFolderError {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

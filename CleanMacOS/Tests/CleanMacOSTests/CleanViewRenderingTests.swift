import AppKit
import SwiftUI
import Testing
@testable import CleanMacOS

@MainActor
struct CleanViewRenderingTests {
    @Test func cleanRendersAtCompactAndWideWidthsWithoutStartingCleanup() throws {
        guard ProcessInfo.processInfo.environment["MACKIT_CAPTURE_CLEAN"] == "1" else { return }
        _ = NSApplication.shared
        let vm = AppViewModel(probeAccess: { true })
        vm.statusMessage = "Fixture preview. No user files were scanned."
        for width: CGFloat in [760, 1120] {
            let view = NSHostingView(rootView: CleanDiskView().environmentObject(vm))
            view.frame = NSRect(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: "/tmp/mackit-clean-\(Int(width)).png"))
            #expect(!vm.isCleaning && !vm.isScanning && vm.selectedArtifacts.isEmpty)
            window.contentView = nil
        }
    }

    @Test func everyCleanSectionFitsTheSmallestWindow() {
        _ = NSApplication.shared
        let vm = AppViewModel(probeAccess: { true })
        vm.artifacts = [Artifact(path: "/tmp/mackit-fit", name: "Movies", size: 1, category: .personal, description: "", needsSudo: false)]
        let pages = [AnyView(CleanDiskView()), AnyView(LargeFilesView()), AnyView(UninstallView())]
            + [CleanSection.worktrees, .models, .system].map { AnyView(CleanSpecializedView(section: $0)) }
        for page in pages {
            let smallest = NSHostingController(rootView: page.environmentObject(vm)).sizeThatFits(in: .zero)
            #expect(smallest.height < 540 && smallest.width < 610)
        }
    }
}

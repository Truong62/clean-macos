import SwiftUI

struct MenuPanelView: View {
    @EnvironmentObject private var layout: MenuPanelLayout
    @EnvironmentObject private var studio: RecordingStudio
    @EnvironmentObject private var monitor: SystemMonitor
    @EnvironmentObject private var recorder: ScreenRecorder
    @EnvironmentObject private var agentRecording: AgentRecordingIndicator
    @EnvironmentObject private var keepAwake: KeepAwake
    @EnvironmentObject private var clipboard: ClipboardViewModel
    @EnvironmentObject private var shelf: ShelfController
    @EnvironmentObject private var screenshot: ScreenshotController
    @EnvironmentObject private var brightness: BrightnessController
    @EnvironmentObject private var mixer: MixerController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Menu Panel").font(.system(size: 20, weight: .bold))
            PanelMicroText(text: "Choose what appears and arrange it in your preferred order. Changes are saved immediately.")
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Sections").font(.system(size: 14, weight: .bold))
                    PanelMicroText(text: "The header and active recording indicators always stay visible.")
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(layout.settings.order) { section in sectionRow(section) }
                        }
                    }
                    PanelButton("Reset to default", detail: "Restore the original order and switches") {
                        layout.settings = MenuPanelSettings()
                        screenshot.settings.menuTile = ScreenshotSettings().menuTile
                        studio.settings.menuTile = RecorderSettings().menuTile
                        clipboard.options.showsInMenuPanel = ClipboardOptions().showsInMenuPanel
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Live preview").font(.system(size: 14, weight: .bold))
                    PanelMicroText(text: "Actual size · 300 pt wide. Preview controls are inactive.")
                    ScrollView {
                        MenuBarView(studio: studio, monitor: monitor, recorder: recorder, agentRecording: agentRecording,
                                    keepAwake: keepAwake, clipboard: clipboard, shelf: shelf, screenshot: screenshot,
                                    brightness: brightness, isPreview: true)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    }
                }.frame(width: 300)
            }
        }
        .padding(24)
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .font(.system(size: 12))
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sectionRow(_ section: MenuPanelSection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(section.title, isOn: visibility(section)).toggleStyle(.switch)
            PanelMicroText(text: unavailablePage(section) == nil ? section.detail : "Feature is off. Enable it on its page before this section can appear.")
            HStack(alignment: .top, spacing: 12) {
                moveButton(section, by: -1, title: "Up", symbol: "arrow.up")
                moveButton(section, by: 1, title: "Down", symbol: "arrow.down")
                if let page = unavailablePage(section) {
                    PanelButton("Open feature", detail: "Go to \(section.title) settings") {
                        NotificationCenter.default.post(name: .openSidebarPage, object: page)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func moveButton(_ section: MenuPanelSection, by offset: Int, title: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { layout.settings.move(section, by: offset) } label: {
                Label(title, systemImage: symbol)
            }
            .controlSize(.small)
            .disabled(offset < 0 ? layout.settings.order.first == section : layout.settings.order.last == section)
            .accessibilityLabel("Move \(section.title) \(title.lowercased())")
            PanelMicroText(text: offset < 0 ? "Move earlier" : "Move later")
        }
    }

    private func visibility(_ section: MenuPanelSection) -> Binding<Bool> {
        switch section {
        case .screenshot: $screenshot.settings.menuTile
        case .recording: $studio.settings.menuTile
        case .clipboard: $clipboard.options.showsInMenuPanel
        default: Binding(get: { layout.settings.isShown(section) }, set: { layout.settings.setShown(section, $0) })
        }
    }

    private func unavailablePage(_ section: MenuPanelSection) -> SidebarPage? {
        switch section {
        case .brightness where !brightness.settings.isEnabled: .displays
        case .mixer where !mixer.settings.isEnabled: .sound
        case .shelf where !shelf.settings.isEnabled: .files
        default: nil
        }
    }
}

struct MenuPanelRAMTile: View {
    var isPreview: Bool
    @StateObject private var ram = RAMViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RAM").bold()
            if ram.memoryUsage.totalBytes > 0 {
                Text("\(ram.memoryUsage.pressure.rawValue) memory pressure")
                ForEach(Array(ram.processes.filter { $0.kind == .app }.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(3))) { process in
                    HStack {
                        Text(process.name).lineLimit(1)
                        Spacer()
                        Text(formatBytes(Int64(clamping: process.memoryBytes)))
                    }
                    PanelMicroText(text: "Memory used by this app")
                }
            } else {
                PanelMicroText(text: isPreview ? "Memory pressure and top apps load when you open the menu panel." : "Reading memory pressure and running apps…")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .onAppear { if !isPreview { ram.startRefreshing() } }
        .onDisappear { if !isPreview { ram.stopRefreshing() } }
    }
}

struct MenuPanelUsageTile: View {
    @EnvironmentObject private var usage: AIUsageMonitor
    var isPreview: Bool
    var openPage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AI Usage").bold()
            if usage.settings.isEnabled {
                if let block = UsageMath.activeBlock(of: usage.rows, now: Date(), prices: usage.prices) {
                    Text("Claude · \(block.usage.tokens.total.formatted()) tokens")
                    PanelMicroText(text: "Estimated session ends \(block.end.formatted(date: .omitted, time: .shortened)). Claude logs do not expose the account limit.")
                } else {
                    PanelMicroText(text: "Claude: no active session. Account limit is unavailable in local logs.")
                }
                if let limits = usage.limits, !limits.windows.isEmpty {
                    ForEach(Array(limits.windows.enumerated()), id: \.offset) { _, window in
                        Text("Codex \(window.title) · \(Int(window.percent(at: Date())))% used")
                        PanelMicroText(text: window.resetDate.map { "Resets \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Reset time unavailable")
                    }
                } else {
                    PanelMicroText(text: "Codex: no limit data in local logs yet.")
                }
                if let message = usage.message { PanelMicroText(text: message) }
            } else {
                PanelMicroText(text: "Usage tracking is off. Enable it on the AI Usage page.")
            }
            PanelButton("Open AI Usage", detail: "View usage details and tracking settings", action: openPage)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
        .onAppear { if !isPreview { usage.setPanelVisible(true) } }
        .onDisappear { if !isPreview { usage.setPanelVisible(false) } }
    }
}

struct MenuPanelCleanDiskTile: View {
    @EnvironmentObject private var vm: AppViewModel
    var open: (@escaping () -> Void) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Clean Disk").bold()
            Text(vm.scanStartedAt == nil ? "No scan yet" : "\(formatBytes(vm.totalCleanableSize)) found")
            PanelButton(vm.isScanning ? "Open scan" : "Scan disk", detail: "Open Clean Disk to scan and review access") {
                open { if !vm.isScanning { Task { await vm.scan() } } }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
    }
}

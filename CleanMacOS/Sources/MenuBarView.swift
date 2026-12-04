import SwiftUI

struct MenuBarView: View {
    @ObservedObject var studio: RecordingStudio
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var recorder: ScreenRecorder
    @ObservedObject var agentRecording: AgentRecordingIndicator
    @ObservedObject var keepAwake: KeepAwake
    @ObservedObject var clipboard: ClipboardViewModel
    @ObservedObject var shelf: ShelfController
    @ObservedObject var screenshot: ScreenshotController
    @ObservedObject var brightness: BrightnessController
    var isPreview = false
    @EnvironmentObject private var layout: MenuPanelLayout
    @EnvironmentObject private var mixer: MixerController
    @EnvironmentObject private var sound: SoundController
    @EnvironmentObject private var usage: AIUsageMonitor
    @EnvironmentObject private var vm: AppViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 12) {
            header
            if case .recording(let since) = recorder.phase { recordingRow(since: since) }
            if agentRecording.isRecording {
                tile("Agent recording") {
                    Text("An AI agent is recording the screen")
                    PanelMicroText(text: "Use the agent's stop recording command to finish.")
                }
            }
            ForEach(layout.settings.order) { section in
                sectionView(section)
            }
        }
        .font(.system(size: 12))
        .padding(.vertical, 12)
        .frame(width: 300)
        .onAppear { if !isPreview { monitor.popoverDidOpen() } }
        .onDisappear { if !isPreview { monitor.popoverDidClose() } }
    }

    @ViewBuilder private func sectionView(_ section: MenuPanelSection) -> some View {
        switch section {
        case .screenshot:
            if screenshot.settings.menuTile {
                tile("Screenshot") {
                    HStack(alignment: .top) {
                        PanelButton("Capture", detail: "Take a screenshot") {
                            NSApp.keyWindow?.orderOut(nil)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { screenshot.start() }
                        }
                        Spacer()
                        PanelButton("Recents", detail: "Open captures") { screenshot.showHistory() }
                    }
                }
            }
        case .recording:
            if studio.settings.menuTile {
                tile("Screen Record") {
                    PanelButton(studio.title, detail: "Use your saved recording options") {
                        NSApp.keyWindow?.orderOut(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { studio.trigger() }
                    }
                }
            }
        case .controls:
            if layout.settings.isShown(section) { controls }
        case .awakeSession:
            if layout.settings.isShown(section), !layout.settings.isShown(.keepAwake), keepAwake.session != nil { awakeTile }
        case .brightness:
            if layout.settings.isShown(section), brightness.settings.isEnabled {
                tile("Brightness") {
                    if brightness.displays.filter(\.isOn).isEmpty {
                        PanelMicroText(text: "No active displays available.")
                    }
                    ForEach(brightness.displays.filter(\.isOn)) { display in
                        BrightnessRow(display: display, isCompact: true).environmentObject(brightness)
                        PanelMicroText(text: "Adjust brightness for \(display.name).")
                    }
                }
            }
        case .mixer:
            if layout.settings.isShown(section), mixer.settings.isEnabled {
                tile("Volume mixer") {
                    DisclosureGroup("App outputs") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Fine volume keys", isOn: $mixer.settings.fineVolumeKeys)
                            PanelMicroText(text: "Use smaller volume steps with your keyboard.")
                            ForEach(mixer.visibleApps) { app in
                                Text(app.name).bold()
                                MixerOutputPicker(app: app, mixer: mixer, sound: sound, airPlay: mixer.airPlay)
                                PanelMicroText(text: "Choose the output for \(app.name).")
                            }
                            if mixer.visibleApps.isEmpty { PanelMicroText(text: "No apps are playing audio.") }
                        }
                    }
                    PanelMicroText(text: "Expand to route audio from individual apps.")
                }
            }
        case .shelf:
            if layout.settings.isShown(section), shelf.settings.isEnabled {
                tile("Shelf · \(shelf.items.count) items") {
                    PanelButton(shelf.isOpen ? "Close Shelf" : "Open Shelf", detail: "Show or hide your parked files and items") { shelf.toggle() }
                }
            }
        case .clipboard:
            if clipboard.options.showsInMenuPanel, !clipboard.items.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ClipboardMenuCard(clipboard: clipboard)
                    PanelMicroText(text: "Select a recent item to copy it again.").padding(.horizontal, 14)
                }
            }
        case .stats:
            if layout.settings.isShown(section) {
                tile("System stats") {
                    HStack {
                        stat("CPU", String(format: "%.0f%%", monitor.cpuUsage))
                        stat("RAM", monitor.memUsedStr)
                        stat("Disk", monitor.diskUsedStr)
                    }
                    PanelMicroText(text: "\(monitor.diskFreeStr) free · up \(monitor.uptime)")
                }
            }
        case .aiUsage:
            if layout.settings.isShown(section) {
                MenuPanelUsageTile(usage: usage, isPreview: isPreview) { openMain(.aiUsage) }
            }
        case .keepAwake:
            if layout.settings.isShown(section) { awakeTile }
        case .sound:
            if layout.settings.isShown(section) {
                tile("Sound") {
                    Picker("Output", selection: Binding(get: { sound.defaultOutput ?? 0 }, set: { id in
                        if let device = sound.outputs.first(where: { $0.id == id }) { sound.setDefaultOutput(device) }
                    })) {
                        if sound.defaultOutput == nil { Text("No output").tag(UInt32(0)) }
                        ForEach(sound.outputs) { device in Text(device.name).tag(device.id) }
                    }
                    PanelMicroText(text: "Choose where system audio plays.")
                    PanelButton(sound.isMicMuted ? "Unmute microphones" : "Mute microphones", detail: "Change mute for connected microphones") { sound.toggleMicMute() }
                }
            }
        case .ram:
            if layout.settings.isShown(section) { MenuPanelRAMTile(isPreview: isPreview) }
        case .cleanDisk:
            if layout.settings.isShown(section) {
                tile("Clean Disk") {
                    Text(vm.scanStartedAt == nil ? "No scan yet" : "\(formatBytes(vm.totalCleanableSize)) found")
                    PanelButton(vm.isScanning ? "Open scan" : "Scan disk", detail: "Open Clean Disk to scan and review access") {
                        openMain(.cleanDisk) { if !vm.isScanning { Task { await vm.scan() } } }
                    }
                }
            }
        }
    }

    private func openMain(_ page: SidebarPage? = nil, then action: @escaping () -> Void = {}) {
        let popover = NSApp.keyWindow
        openWindow(id: "main")
        DispatchQueue.main.async {
            MainWindowController.show()
            if let page { NotificationCenter.default.post(name: .openSidebarPage, object: page) }
            if popover?.title != MainWindowController.title { popover?.close() }
            action()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("MacKit").font(.system(size: 14, weight: .bold))
            Spacer(minLength: 0)
            headerButton("slider.horizontal.3", "Customize") {
                UserDefaults.standard.set(SettingsTab.menuPanel.rawValue, forKey: SettingsTab.storageKey)
                openMain(.settings)
            }
            headerButton("macwindow", "Open") { openMain() }
            headerButton("power", "Quit") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 14)
    }

    private func headerButton(_ icon: String, _ text: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 4) {
            Button(action: action) { Image(systemName: icon).frame(width: 24, height: 22) }
                .buttonStyle(.plain).accessibilityLabel(text)
            PanelMicroText(text: text)
        }
    }

    private var controls: some View {
        let controls = QuickControls()
        return tile("Quick controls") {
            HStack(alignment: .top, spacing: 8) {
                headerButton("moon.fill", "Dark mode") { Task.detached { controls.setDarkMode(!controls.isDarkMode) } }
                Spacer(minLength: 0)
                headerButton("lock.fill", "Lock") { controls.lockScreen() }
                Spacer(minLength: 0)
                headerButton("display", "Sleep") { controls.sleepDisplay() }
                Spacer(minLength: 0)
                headerButton("sparkles.tv", "Saver") { controls.startScreenSaver() }
            }
        }
    }

    private func recordingRow(since: Date) -> some View {
        tile("Recording") {
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(ScreenRecording.elapsed(context.date.timeIntervalSince(since)))
            }
            PanelButton("Stop recording", detail: "Finish and save this recording") { Task { await recorder.stop() } }
        }
    }

    private var awakeTile: some View {
        tile("Keep Awake") {
            if let session = keepAwake.session {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(session.remaining(now: context.date).map { "\(KeepAwakeSession.countdown($0)) remaining" } ?? "Until you stop it")
                }
                PanelButton("Stop", detail: "Allow your Mac to sleep again") { keepAwake.stop() }
            } else {
                PanelButton("Start for 1 hour", detail: "Keep your Mac awake using your saved options") { keepAwake.start(.minutes(60)) }
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).bold()
            PanelMicroText(text: title)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tile<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).bold()
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 10)
    }
}

struct PanelMicroText: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct PanelButton: View {
    let title: String
    let detail: String
    let action: () -> Void

    init(_ title: String, detail: String, action: @escaping () -> Void) {
        self.title = title
        self.detail = detail
        self.action = action
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(title, action: action).controlSize(.small)
            PanelMicroText(text: detail)
        }
    }
}
struct MenuIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .background(isHovered ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .onHover { isHovered = $0 }
        .help(help)
    }
}


struct MenuPanelPopover<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @State private var height: CGFloat = 600

    var body: some View {
        ScrollView {
            content()
                .background {
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { height = geometry.size.height }
                            .onChange(of: geometry.size.height) { _, value in height = value }
                    }
                }
        }
        .frame(width: 300, height: min(height, 600))
    }
}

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
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 8) {
            header
            VStack(spacing: 6) {
                if case .recording(let since) = recorder.phase { recordingRow(since: since) }
                if agentRecording.isRecording {
                    MenuPanelTile(.recording, title: "Agent recording") {
                        PanelMicroText(text: "An AI agent is recording. Use its stop recording command to finish.")
                    }
                }
                ForEach(MenuPanelSettings.rows(for: visibleSections), id: \.self) { row in
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(row) { section in sectionView(section).frame(maxWidth: .infinity) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 8)
        }
        .font(.system(size: 12))
        .padding(.vertical, 8)
        .frame(width: 300)
        .onAppear { if !isPreview { monitor.popoverDidOpen() } }
        .onDisappear { if !isPreview { monitor.popoverDidClose() } }
    }

    private var visibleSections: [MenuPanelSection] {
        layout.settings.order.filter { section in
            switch section {
            case .screenshot: screenshot.settings.menuTile
            case .recording: studio.settings.menuTile
            case .clipboard: clipboard.options.showsInMenuPanel && !clipboard.items.isEmpty
            case .awakeSession: layout.settings.isShown(section) && !layout.settings.isShown(.keepAwake) && keepAwake.session != nil
            case .brightness: layout.settings.isShown(section) && brightness.settings.isEnabled
            case .mixer: layout.settings.isShown(section) && mixer.settings.isEnabled
            case .shelf: layout.settings.isShown(section) && shelf.settings.isEnabled
            default: layout.settings.isShown(section)
            }
        }
    }

    @ViewBuilder private func sectionView(_ section: MenuPanelSection) -> some View {
        switch section {
        case .screenshot:
            MenuPanelCompactTile(section, detail: "Take a screenshot", action: {
                NSApp.keyWindow?.orderOut(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { screenshot.start() }
            }, accessory: {
                Button { screenshot.showHistory() } label: {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 12)).foregroundStyle(section.tint)
                }
                .buttonStyle(.plain)
                .help("Open captures")
                .accessibilityLabel("Open captures")
            })
        case .recording:
            MenuPanelCompactTile(section, detail: "Open recording studio") {
                NSApp.keyWindow?.orderOut(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { studio.trigger() }
            }
        case .controls:
            controls
        case .awakeSession, .keepAwake:
            awakeTile(section)
        case .brightness:
            MenuPanelTile(section) {
                if brightness.displays.filter(\.isOn).isEmpty {
                    PanelMicroText(text: "No active displays available.")
                }
                ForEach(brightness.displays.filter(\.isOn)) { display in
                    BrightnessRow(display: display, isCompact: true).environmentObject(brightness)
                    PanelMicroText(text: "Adjust brightness for \(display.name).")
                }
            }
        case .mixer:
            MenuPanelTile(section) {
                DisclosureGroup("App outputs") {
                    VStack(alignment: .leading, spacing: 6) {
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
                PanelMicroText(text: "Expand to route individual apps.")
            }
        case .shelf:
            MenuPanelCompactTile(section, detail: "\(shelf.isOpen ? "Close" : "Open") · \(shelf.items.count) items") { shelf.toggle() }
        case .clipboard:
            MenuPanelTile(section) {
                ClipboardMenuCard(clipboard: clipboard)
            }
        case .stats:
            MenuPanelTile(section) {
                HStack(spacing: 10) {
                    stat("CPU", String(format: "%.0f%%", monitor.cpuUsage), fraction: monitor.cpuUsage / 100, color: .blue)
                    stat("RAM", monitor.memUsedStr, fraction: monitor.memPercent / 100, color: .green)
                    stat("Disk", monitor.diskUsedStr, fraction: monitor.diskPercent / 100, color: .orange)
                }
                PanelMicroText(text: "\(monitor.diskFreeStr) free · up \(monitor.uptime)")
            }
        case .aiUsage:
            MenuPanelUsageTile(isPreview: isPreview) { openMain(.aiUsage) }
        case .sound:
            MenuPanelTile(section) {
                Picker("Output", selection: Binding(get: { sound.defaultOutput ?? 0 }, set: { id in
                    if let device = sound.outputs.first(where: { $0.id == id }) { sound.setDefaultOutput(device) }
                })) {
                    if sound.defaultOutput == nil { Text("No output").tag(UInt32(0)) }
                    ForEach(sound.outputs) { device in Text(device.name).tag(device.id) }
                }
                PanelMicroText(text: "Choose where system audio plays.")
                PanelButton(sound.isMicMuted ? "Unmute microphones" : "Mute microphones", detail: "Change mute for connected microphones") { sound.toggleMicMute() }
            }
        case .ram:
            MenuPanelRAMTile(isPreview: isPreview)
        case .cleanDisk:
            MenuPanelCleanDiskTile { action in openMain(.cleanDisk, then: action) }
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
            headerButton("slider.horizontal.3", "Customize", color: .blue) {
                UserDefaults.standard.set(SettingsTab.menuPanel.rawValue, forKey: SettingsTab.storageKey)
                openMain(.settings)
            }
            headerButton("macwindow", "Open", color: .green) { openMain() }
            headerButton("power", "Quit", color: .red) { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 14)
    }

    private func headerButton(_ icon: String, _ text: String, color: Color, round: Bool = false, action: @escaping () -> Void) -> some View {
        VStack(spacing: 4) {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(round ? .white : color)
                    .frame(width: round ? 30 : 24, height: round ? 30 : 22)
                    .background(round ? color : .clear, in: Circle())
            }
                .buttonStyle(.plain).accessibilityLabel(text)
            PanelMicroText(text: text)
        }
    }

    private var controls: some View {
        let controls = QuickControls()
        return MenuPanelTile(.controls) {
            HStack(alignment: .top, spacing: 8) {
                headerButton("moon.fill", "Dark mode", color: .indigo, round: true) { Task.detached { controls.setDarkMode(!controls.isDarkMode) } }
                Spacer(minLength: 0)
                headerButton("lock.fill", "Lock", color: .blue, round: true) { controls.lockScreen() }
                Spacer(minLength: 0)
                headerButton("display", "Sleep", color: .teal, round: true) { controls.sleepDisplay() }
                Spacer(minLength: 0)
                headerButton("sparkles.tv", "Saver", color: .purple, round: true) { controls.startScreenSaver() }
            }
        }
    }

    private func recordingRow(since: Date) -> some View {
        MenuPanelTile(.recording, title: "Recording") {
            TimelineView(.periodic(from: since, by: 1)) { context in
                Text(ScreenRecording.elapsed(context.date.timeIntervalSince(since))).bold().foregroundStyle(.red)
            }
            PanelButton("Stop recording", detail: "Finish and save this recording") { Task { await recorder.stop() } }
        }
    }

    private func awakeTile(_ section: MenuPanelSection) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let detail = keepAwake.session.map { session in
                session.remaining(now: context.date).map { "\(KeepAwakeSession.countdown($0)) · Tap to stop" } ?? "Tap to stop"
            } ?? "Start for 1 hour"
            MenuPanelCompactTile(section, detail: detail, emphasizesDetail: keepAwake.session != nil) {
                if keepAwake.session != nil { keepAwake.stop() } else { keepAwake.start(.minutes(60)) }
            }
        }
    }

    private func stat(_ title: String, _ value: String, fraction: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).bold().foregroundStyle(color)
            GeometryReader { geometry in
                RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.2))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2).fill(color)
                            .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                    }
            }.frame(height: 4)
            PanelMicroText(text: title)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension MenuPanelSection {
    var tint: Color {
        switch self {
        case .screenshot: .purple
        case .recording: .red
        case .controls: .indigo
        case .awakeSession, .keepAwake: .orange
        case .brightness: .yellow
        case .mixer: .pink
        case .shelf: .brown
        case .clipboard: .cyan
        case .stats, .sound: .blue
        case .aiUsage: .mint
        case .ram: .green
        case .cleanDisk: .teal
        }
    }

    var symbol: String {
        switch self {
        case .screenshot: "camera.viewfinder"
        case .recording: "record.circle"
        case .controls: "switch.2"
        case .awakeSession, .keepAwake: "cup.and.saucer.fill"
        case .brightness: "sun.max.fill"
        case .mixer: "slider.vertical.3"
        case .shelf: "tray.full.fill"
        case .clipboard: "doc.on.clipboard.fill"
        case .stats: "gauge.with.dots.needle.33percent"
        case .aiUsage: "sparkles"
        case .sound: "speaker.wave.2.fill"
        case .ram: "memorychip.fill"
        case .cleanDisk: "internaldrive.fill"
        }
    }
}

struct MenuPanelSectionIcon: View {
    let section: MenuPanelSection

    var body: some View {
        Image(systemName: section.symbol)
            .font(.system(size: 12))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(section.tint, in: Circle())
            .accessibilityHidden(true)
    }
}

struct MenuPanelTile<Content: View>: View {
    let section: MenuPanelSection
    var title: String?
    @ViewBuilder var content: () -> Content

    init(_ section: MenuPanelSection, title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.section = section
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                MenuPanelSectionIcon(section: section)
                Text(title ?? section.title).font(.system(size: 12, weight: .bold))
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .tint(section.tint)
    }
}

struct MenuPanelCompactTile<Accessory: View>: View {
    let section: MenuPanelSection
    let detail: String
    var emphasizesDetail: Bool
    let action: () -> Void
    @ViewBuilder var accessory: () -> Accessory

    init(_ section: MenuPanelSection, detail: String, emphasizesDetail: Bool = false,
         action: @escaping () -> Void, @ViewBuilder accessory: @escaping () -> Accessory) {
        self.section = section
        self.detail = detail
        self.emphasizesDetail = emphasizesDetail
        self.action = action
        self.accessory = accessory
    }

    init(_ section: MenuPanelSection, detail: String, emphasizesDetail: Bool = false, action: @escaping () -> Void) where Accessory == EmptyView {
        self.init(section, detail: detail, emphasizesDetail: emphasizesDetail, action: action, accessory: { EmptyView() })
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 2) {
                    MenuPanelSectionIcon(section: section)
                    Text(section == .awakeSession ? "Keep Awake" : section.title)
                        .font(.system(size: 12, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.trailing, section == .screenshot ? 8 : 0)
                .frame(minHeight: 24)
                PanelMicroText(text: detail, color: emphasizesDetail ? section.tint : .secondary)
                    .fontWeight(emphasizesDetail ? .bold : .regular)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .topTrailing) { accessory().padding(10) }
    }
}

struct PanelMicroText: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text).font(.system(size: 10)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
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
        .scrollIndicators(.never)
        .frame(width: 300, height: min(height, 600))
    }
}

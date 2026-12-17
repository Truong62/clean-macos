import SwiftUI
import AppKit
import KeyboardShortcuts

enum AppLaunchDecision {
    static func isLoginLaunch(eventID: AEEventID?, propertyData: OSType?) -> Bool {
        eventID == kAEOpenApplication && propertyData == keyAELaunchedAsLogInItem
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showMainWindow),
                                                            name: MCPApplicationDelegate.reopenNotification, object: nil)
    }

    @objc private func showMainWindow(_ notification: Notification) {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                                           targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        _ = try? event.sendEvent(options: .noReply, timeout: TimeInterval(kAEDefaultTimeout))
        DispatchQueue.main.async { MainWindowController.show() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LegacyDataCleanup.removeJiraData()
        StartupRoutine.start()
        let event = NSAppleEventManager.shared().currentAppleEvent
        if !AppLaunchDecision.isLoginLaunch(eventID: event?.eventID,
                                            propertyData: event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue) {
            DispatchQueue.main.async { MainWindowController.show() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        HyperKeyMapping.restoreIfNeeded()
        PictureDimmer.restoreAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            MainWindowController.show(sender)
        }
        return true
    }
}

@main
enum AppEntry {
    static func main() {
        if let index = CommandLine.arguments.firstIndex(of: CleanCLI.flag) {
            CleanCLI.run(Array(CommandLine.arguments[(index + 1)...]))
        }
        if CommandLine.arguments.contains(PointerRecovery.flag) {
            exit(PointerRecovery.restore() ? 0 : 1)
        }
        _ = PointerRecovery.restore()
        if CommandLine.arguments.contains(SwitcherCrashRecovery.flag) { SwitcherCrashRecovery.run() }
        if CommandLine.arguments.contains(RecordingMCPServer.flag) {
            RecordingMCPServer.run()
        }
        DispatchQueue.global(qos: .utility).async { AIAssistantSetup().launch() }
        CleanMacOSApp.main()
    }
}

struct CleanMacOSApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var vm = AppViewModel()
    @StateObject private var menuPanel = MenuPanelLayout()
    @StateObject private var updater = UpdaterViewModel()
    @StateObject private var secureInput: SecureInputController
    @StateObject private var clipboard: ClipboardViewModel
    @StateObject private var snippets: SnippetExpander
    @StateObject private var monitor: SystemMonitor
    @StateObject private var recordingStudio: RecordingStudio
    @StateObject private var videoEditors: VideoEditors
    @StateObject private var recorder: ScreenRecorder
    @StateObject private var agentRecording = AgentRecordingIndicator()
    @StateObject private var account = AccountViewModel()
    @StateObject private var keyboard: VietnameseKeyboard
    @StateObject private var keepAwake: KeepAwake
    @StateObject private var bluetooth = BluetoothSleepGuard()
    @StateObject private var switcher: SwitcherController
    @StateObject private var windows: WindowManager
    @StateObject private var input: InputController
    @StateObject private var mouseTools: MouseToolsController
    @StateObject private var pointer: PointerAccelerationController
    @StateObject private var trackpadMiddle: TrackpadMiddleController
    @StateObject private var finder = FinderTools()
    @StateObject private var diskImages = DiskImageWatcher()
    @StateObject private var shelf: ShelfController
    @StateObject private var brightness: BrightnessController
    @StateObject private var commandBar: CommandBarController
    @StateObject private var screenshotEditor: ScreenshotEditorController
    @StateObject private var screenshot: ScreenshotController
    @StateObject private var screenTools: ScreenTools
    @StateObject private var scratchpad: ScratchpadController
    @StateObject private var camera: CameraPreviewController
    @StateObject private var quitApps: QuitAppsController
    @StateObject private var radial: RadialMenuController
    @StateObject private var quickPanel: QuickPanelController
    @StateObject private var sound: SoundController
    @StateObject private var mixer: MixerController
    @StateObject private var homebrew: HomebrewController
    @StateObject private var appUpdates: AppUpdatesController
    @StateObject private var mediaTools = MediaToolsController()
    @StateObject private var aiUsage: AIUsageMonitor
    @AppStorage("showMenuBar") private var showMenuBar = true
    @State private var panelController: ClipboardPanelController?

    init() {
        _pointer = StateObject(wrappedValue: PointerAccelerationController())
        let input = InputController()
        _input = StateObject(wrappedValue: input)
        let trackpadMiddle = TrackpadMiddleController()
        trackpadMiddle.isCleaning = { [weak input] in input?.isCleaning ?? false }
        _trackpadMiddle = StateObject(wrappedValue: trackpadMiddle)
        let mouseTools = MouseToolsController()
        mouseTools.inputSettings = { [weak input] in input?.settings ?? InputSettings() }
        _mouseTools = StateObject(wrappedValue: mouseTools)
        _secureInput = StateObject(wrappedValue: SecureInputController())
        let clipboard = ClipboardViewModel()
        _clipboard = StateObject(wrappedValue: clipboard)
        let snippets = SnippetExpander(clipboard: clipboard)
        _snippets = StateObject(wrappedValue: snippets)
        let sound = SoundController()
        _sound = StateObject(wrappedValue: sound)
        let mixer = MixerController(sound: sound)
        _mixer = StateObject(wrappedValue: mixer)
        let monitor = SystemMonitor(store: .standard)
        _monitor = StateObject(wrappedValue: monitor)
        let aiUsage = AIUsageMonitor()
        _aiUsage = StateObject(wrappedValue: aiUsage)
        let keyboard = VietnameseKeyboard()
        _keyboard = StateObject(wrappedValue: keyboard)
        let keepAwake = KeepAwake()
        _keepAwake = StateObject(wrappedValue: keepAwake)
        let shelf = ShelfController()
        _shelf = StateObject(wrappedValue: shelf)
        let screenshotEditor = ScreenshotEditorController(shelf: shelf)
        _screenshotEditor = StateObject(wrappedValue: screenshotEditor)
        ScreenshotEditorBridge.open = { screenshotEditor.open($0) }
        let brightness = BrightnessController()
        _brightness = StateObject(wrappedValue: brightness)
        let screenTools = ScreenTools()
        _screenTools = StateObject(wrappedValue: screenTools)
        let recorder = ScreenRecorder()
        _recorder = StateObject(wrappedValue: recorder)
        let screenshot = ScreenshotController(screenTools: screenTools, shelf: shelf, recorder: recorder)
        let recordingStudio = RecordingStudio(recorder: recorder)
        _recordingStudio = StateObject(wrappedValue: recordingStudio)
        let videoEditors = VideoEditors(studio: recordingStudio)
        _videoEditors = StateObject(wrappedValue: videoEditors)
        recordingStudio.capture = screenshot
        screenshot.recordingStudio = recordingStudio
        recordingStudio.openEditor = { [weak videoEditors] url, tracks in Task { await videoEditors?.open(url, tracks: tracks) } }
        recordingStudio.saved = { [weak screenshot] url in Task { await screenshot?.rememberRecording(url) } }
        screenTools.screenshot = screenshot
        _screenshot = StateObject(wrappedValue: screenshot)
        let scratchpad = ScratchpadController()
        _scratchpad = StateObject(wrappedValue: scratchpad)
        let camera = CameraPreviewController()
        _camera = StateObject(wrappedValue: camera)
        let quitApps = QuitAppsController()
        _quitApps = StateObject(wrappedValue: quitApps)
        let switcher = SwitcherController()
        _switcher = StateObject(wrappedValue: switcher)
        let windows = WindowManager()
        _windows = StateObject(wrappedValue: windows)
        let homebrew = HomebrewController()
        _homebrew = StateObject(wrappedValue: homebrew)
        _appUpdates = StateObject(wrappedValue: AppUpdatesController(homebrew: homebrew))
        let context = CommandContext(keepAwake: keepAwake, sound: sound, brightness: brightness, clipboard: clipboard, snippets: snippets, shelf: shelf,
                                     screenTools: screenTools, scratchpad: scratchpad, camera: camera, quitApps: quitApps, switcher: switcher) { page in
            MainWindowController.show()
            NotificationCenter.default.post(name: .openSidebarPage, object: page)
        }
        _commandBar = StateObject(wrappedValue: CommandBarController(context: context))
        _radial = StateObject(wrappedValue: RadialMenuController(context: context, windows: windows))
        _quickPanel = StateObject(wrappedValue: QuickPanelController(context: context))
        KeyboardShortcuts.onKeyUp(for: .toggleKeepAwake) {
            MainActor.assumeIsolated { keepAwake.toggle() }
        }
    }

    var body: some Scene {
        Window(MainWindowController.title, id: "main") {
            ContentView()
                .environmentObject(vm)
                .environmentObject(menuPanel)
                .environmentObject(agentRecording)
                .environmentObject(updater)
                .environmentObject(clipboard)
                .environmentObject(secureInput)
                .environmentObject(recorder)
                .environmentObject(recordingStudio)
                .environmentObject(videoEditors)
                .environmentObject(account)
                .environmentObject(keyboard)
                .environmentObject(keepAwake)
                .environmentObject(bluetooth)
                .environmentObject(windows)
                .environmentObject(switcher)
                .environmentObject(input)
                .environmentObject(mouseTools)
                .environmentObject(pointer)
                .environmentObject(trackpadMiddle)
                .environmentObject(snippets)
                .environmentObject(finder)
                .environmentObject(diskImages)
                .environmentObject(shelf)
                .environmentObject(brightness)
                .environmentObject(sound)
                .environmentObject(mixer)
                .environmentObject(commandBar)
                .environmentObject(radial)
                .environmentObject(quickPanel)
                .environmentObject(screenTools)
                .environmentObject(screenshotEditor)
                .environmentObject(screenshot)
                .environmentObject(scratchpad)
                .environmentObject(camera)
                .environmentObject(quitApps)
                .environmentObject(aiUsage)
                .environmentObject(monitor)
                .environmentObject(homebrew)
                .environmentObject(appUpdates)
                .environmentObject(mediaTools)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear {
                    Task { await account.refreshSession() }
                    setAppIcon()
                    monitor.startSampling(interval: 3)
                    clipboard.startMonitoring()
                    if panelController == nil {
                        let controller = ClipboardPanelController(clipboard: clipboard)
                        panelController = controller
                        KeyboardShortcuts.onKeyUp(for: .showClipboardHistory) {
                            controller.toggle()
                        }
                    }
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1100, height: 750)
        .commands {
            // Disable New Window (Cmd+N)
            CommandGroup(replacing: .newItem) { }

            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)

                Toggle("Automatically Check for Updates", isOn: updater.automaticallyChecksForUpdates)
            }

            CommandGroup(after: .toolbar) {
                Button("Scan") {
                    Task { await vm.scan() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }

        MenuBarExtra(isInserted: .changing(get: { showMenuBar }, set: { showMenuBar = $0 })) {
            MenuPanelPopover {
                MenuBarView(studio: recordingStudio, monitor: monitor, recorder: recorder, agentRecording: agentRecording, keepAwake: keepAwake, clipboard: clipboard, shelf: shelf, screenshot: screenshot, brightness: brightness)
                    .environmentObject(sound)
                    .environmentObject(mixer)
                    .environmentObject(menuPanel)
                    .environmentObject(vm)
                    .environmentObject(aiUsage)
            }
        } label: {
            Label(monitor.showsCPUReadout ? "" : String(format: " %.0f%%", monitor.latestCPU), systemImage: recorder.isRecording || agentRecording.isRecording ? "record.circle.fill" : keepAwake.isActive ? "cup.and.saucer.fill" : "square.grid.2x2.fill")
        }
        .menuBarExtraStyle(.window)

        MenuBarExtra(isInserted: .changing(get: { monitor.showsReadouts }, set: { isInserted in if !isInserted { monitor.settings.readouts = [] } })) {
            MonitorMenu(monitor: monitor)
        } label: {
            Image(nsImage: monitor.readoutImage)
        }
        .menuBarExtraStyle(.menu)

        MenuBarExtra(isInserted: .changing(get: { keyboard.preferences.isEnabled }, set: { value in keyboard.update { $0.isEnabled = value } })) {
            TypingMenu(keyboard: keyboard)
        } label: {
            Image(nsImage: TypingBadge.image(keyboard.isVietnamese ? "V" : "E"))
        }
        .menuBarExtraStyle(.menu)

        MenuBarExtra(isInserted: .changing(get: { sound.settings.showsMicBadge && sound.isMicMuted },
                                         set: { isInserted in if !isInserted && sound.isMicMuted { sound.settings.showsMicBadge = false } })) {
            MicBadgeMenu(sound: sound)
        } label: {
            Image(nsImage: MicBadge.image)
        }
        .menuBarExtraStyle(.menu)

        MenuBarExtra(isInserted: .changing(get: { clipboard.options.showsLatestInMenuBar && clipboard.latestItem != nil },
                                         set: { isInserted in
                                             if !isInserted && clipboard.latestItem != nil { clipboard.options.showsLatestInMenuBar = false }
                                         })) {
            ClipboardMenu(clipboard: clipboard)
        } label: {
            Text(clipboard.latestItem?.menuTitle(length: clipboard.options.latestLength) ?? "")
        }
        .menuBarExtraStyle(.menu)
    }

    private func setAppIcon() {
        guard Bundle.main.bundleURL.pathExtension != "app",
              let url = Bundle._module.url(forResource: "icon_512x512@2x", withExtension: "png",
                                           subdirectory: "Assets.xcassets/AppIcon.appiconset"),
              let image = NSImage(contentsOf: url) else { return }
        NSApp.applicationIconImage = image
    }
}

#if canImport(Foundation)
// Make Bundle.module available for both SPM and Xcode builds
private extension Foundation.Bundle {
    static var _module: Bundle {
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }
}
#endif

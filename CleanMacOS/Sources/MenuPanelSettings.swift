import SwiftUI

enum MenuPanelSection: String, Codable, CaseIterable, Identifiable {
    case screenshot, recording, controls, awakeSession, brightness, mixer, shelf, clipboard, stats
    case aiUsage, keepAwake, sound, ram, cleanDisk

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenshot: "Screenshot"
        case .recording: "Screen Record"
        case .controls: "Quick controls"
        case .awakeSession: "Active Keep Awake session"
        case .brightness: "Brightness"
        case .mixer: "Volume mixer"
        case .shelf: "Shelf"
        case .clipboard: "Recent clipboard"
        case .stats: "System stats"
        case .aiUsage: "AI Usage"
        case .keepAwake: "Keep Awake"
        case .sound: "Sound"
        case .ram: "RAM"
        case .cleanDisk: "Clean Disk"
        }
    }

    var detail: String {
        switch self {
        case .screenshot: "Capture a screenshot or open recent captures."
        case .recording: "Start a screen recording with your saved options."
        case .controls: "Change appearance, lock, sleep or start the screen saver."
        case .awakeSession: "Show running sessions when the Keep Awake tile is off."
        case .brightness: "Adjust displays when Brightness is enabled."
        case .mixer: "Route app audio when Volume mixer is enabled."
        case .shelf: "Open your parked items when Shelf is enabled."
        case .clipboard: "Show recent items when clipboard history has content."
        case .stats: "Show CPU, memory and disk usage."
        case .aiUsage: "Show locally tracked Claude and Codex usage."
        case .keepAwake: "Start a one-hour session or stop the current session."
        case .sound: "Choose the output device and mute microphones."
        case .ram: "Show memory pressure and the three largest apps."
        case .cleanDisk: "See the last scan size and scan in the main window."
        }
    }

    var defaultsToShown: Bool {
        ![.aiUsage, .keepAwake, .sound, .ram, .cleanDisk].contains(self)
    }

    var usesFeatureSetting: Bool { [.screenshot, .recording, .clipboard].contains(self) }
}

struct MenuPanelSettings: Codable, Equatable {
    var order = MenuPanelSection.allCases
    var hidden = Set(MenuPanelSection.allCases.filter { !$0.defaultsToShown })

    static func rows(for sections: [MenuPanelSection]) -> [[MenuPanelSection]] {
        let compact: Set<MenuPanelSection> = [.screenshot, .recording, .keepAwake, .awakeSession, .shelf, .cleanDisk]
        var rows: [[MenuPanelSection]] = []
        for section in sections {
            if compact.contains(section), let last = rows.last, last.count == 1, compact.contains(last[0]) {
                rows[rows.count - 1].append(section)
            } else {
                rows.append([section])
            }
        }
        return rows
    }

    func isShown(_ section: MenuPanelSection) -> Bool { !hidden.contains(section) }

    mutating func setShown(_ section: MenuPanelSection, _ shown: Bool) {
        guard !section.usesFeatureSetting else { return }
        if shown { hidden.remove(section) } else { hidden.insert(section) }
    }

    mutating func move(_ section: MenuPanelSection, by offset: Int) {
        guard let index = order.firstIndex(of: section), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
    }

    init() { }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try values.decodeIfPresent([String].self, forKey: .order)
        let known = (stored ?? []).compactMap(MenuPanelSection.init(rawValue:))
        order = []
        for section in known + MenuPanelSection.allCases where !order.contains(section) { order.append(section) }
        if let ids = try values.decodeIfPresent([String].self, forKey: .hidden) {
            hidden = Set(ids.compactMap(MenuPanelSection.init(rawValue:)).filter { !$0.usesFeatureSetting })
            for section in MenuPanelSection.allCases where !known.contains(section) && !section.defaultsToShown {
                hidden.insert(section)
            }
        }
    }
}

@MainActor
final class MenuPanelLayout: ObservableObject {
    static let settingsKey = "menuPanel.layout"
    private let defaults: UserDefaults
    @Published var settings: MenuPanelSettings {
        didSet { defaults.set(try? JSONEncoder().encode(settings), forKey: Self.settingsKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(MenuPanelSettings.self, from: $0) }
            ?? MenuPanelSettings()
    }
}

import Foundation
import Testing
@testable import CleanMacOS

struct MenuPanelSettingsTests {
    @Test func missingDataUsesDefaults() throws {
        let decoded = try JSONDecoder().decode(MenuPanelSettings.self, from: Data("{}".utf8))
        #expect(decoded == MenuPanelSettings())
        #expect(decoded.order == MenuPanelSection.allCases)
        #expect(!decoded.isShown(.ram))
        #expect(decoded.isShown(.controls))
    }

    @Test func oldDataIsNormalized() throws {
        let data = Data(#"{"order":["stats","unknown","stats","controls"],"hidden":["controls","unknown"]}"#.utf8)
        let decoded = try JSONDecoder().decode(MenuPanelSettings.self, from: data)
        #expect(Array(decoded.order.prefix(2)) == [.stats, .controls])
        #expect(decoded.order.count == MenuPanelSection.allCases.count)
        #expect(!decoded.isShown(.controls))
        #expect(!decoded.isShown(.ram))
        #expect(decoded.isShown(.brightness))
    }

    @Test func movingAndToggling() throws {
        var layout = MenuPanelSettings()
        layout.move(.screenshot, by: -1)
        #expect(layout.order.first == .screenshot)
        layout.move(.stats, by: -1)
        #expect(layout.order.firstIndex(of: .stats)! < layout.order.firstIndex(of: .clipboard)!)
        layout.setShown(.ram, true)
        layout.setShown(.controls, false)
        #expect(layout.isShown(.ram))
        #expect(!layout.isShown(.controls))
        let restored = try JSONDecoder().decode(MenuPanelSettings.self, from: JSONEncoder().encode(layout))
        #expect(restored == layout)
    }
}

extension MenuPanelSettingsTests {
    @Test func existingFeatureSwitchesAreNotDuplicated() throws {
        var layout = MenuPanelSettings()
        for section in [MenuPanelSection.screenshot, .recording, .clipboard] {
            layout.setShown(section, false)
            #expect(!layout.hidden.contains(section))
        }
        let decoded = try JSONDecoder().decode(MenuPanelSettings.self, from: Data(#"{"hidden":["screenshot","recording","clipboard"]}"#.utf8))
        #expect(decoded.hidden.isDisjoint(with: [.screenshot, .recording, .clipboard]))
    }

    @Test @MainActor func persistenceAndCorruptDataFallback() throws {
        let name = "MenuPanelTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("old invalid data".utf8), forKey: MenuPanelLayout.settingsKey)
        let layout = MenuPanelLayout(defaults: defaults)
        #expect(layout.settings == MenuPanelSettings())
        layout.settings.setShown(.sound, true)
        layout.settings.move(.sound, by: -1)
        #expect(MenuPanelLayout(defaults: defaults).settings == layout.settings)
        layout.settings = MenuPanelSettings()
        #expect(MenuPanelLayout(defaults: defaults).settings == MenuPanelSettings())
    }
}

extension MenuPanelSettingsTests {
    @Test @MainActor func usageOnlyReadsWhileAConsumerIsVisible() throws {
        let name = "MenuPanelUsageTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(try JSONEncoder().encode(AIUsageSettings(isEnabled: true)), forKey: AIUsageMonitor.settingsKey)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let monitor = AIUsageMonitor(paths: AIUsagePaths(cache: folder.appendingPathComponent("usage"), claude: [], codex: []), defaults: defaults)
        #expect(!monitor.isReading)
        monitor.refresh()
        #expect(!monitor.isReading)
        monitor.setPanelVisible(true)
        #expect(monitor.isReading)
        monitor.setPageVisible(true)
        monitor.setPanelVisible(false)
        #expect(monitor.isReading)
        monitor.setPageVisible(false)
        #expect(!monitor.isReading)
        #expect(monitor.updatedAt == nil)
        monitor.setPanelVisible(true)
        #expect(monitor.isReading)
        monitor.settings.isEnabled = false
        #expect(!monitor.isReading)
        #expect(monitor.rows.isEmpty)
    }
}

extension MenuPanelSettingsTests {
    @Test func compactSectionsPairInOrder() {
        #expect(MenuPanelSettings.rows(for: [.screenshot, .recording, .keepAwake, .awakeSession, .shelf, .cleanDisk]) == [
            [.screenshot, .recording], [.keepAwake, .awakeSession], [.shelf, .cleanDisk]
        ])
    }

    @Test func oddCompactSectionTakesItsOwnRow() {
        #expect(MenuPanelSettings.rows(for: [.screenshot, .recording, .shelf]) == [[.screenshot, .recording], [.shelf]])
    }

    @Test func wideSectionsBreakCompactPairs() {
        #expect(MenuPanelSettings.rows(for: [.screenshot, .stats, .recording, .shelf, .sound, .ram]) == [
            [.screenshot], [.stats], [.recording, .shelf], [.sound], [.ram]
        ])
    }

    @Test func emptySectionsHaveNoRows() {
        #expect(MenuPanelSettings.rows(for: []).isEmpty)
    }
}

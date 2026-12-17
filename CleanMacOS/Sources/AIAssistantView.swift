import SwiftUI

private struct AssistantAction: View {
    let title: String
    let detail: String
    var isMain = false
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isMain {
                Button(action: action) {
                    Text(title).bold().foregroundStyle(.white).padding(.horizontal, 18).padding(.vertical, 8)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            } else {
                Button(title, action: action).buttonStyle(.plain).bold().foregroundStyle(Color.accentColor)
            }
            Text(detail).font(.caption)
        }
    }
}

struct AssistantInvitation: View {
    @EnvironmentObject private var model: AppViewModel
    let open: () -> Void
    @AppStorage(AIAssistantSetup.enabledKey) private var enabled = false
    @AppStorage("aiAssistant.dismissed") private var dismissed = false
    let firstApp: String

    var body: some View {
        if !dismissed, !enabled || !model.hasFullDiskAccess {
            VStack(alignment: .leading, spacing: 10) {
                Text(enabled ? "MacKit is almost ready for \(firstApp)." : "You use \(firstApp). Let it look after this Mac.").bold()
                Text(enabled ? "One step left: let MacKit see your whole disk." : "Ask it to clean up or to find what slows your Mac down.")
                HStack(alignment: .top, spacing: 32) {
                    AssistantAction(title: enabled ? "Continue" : "Set Up", detail: "Open AI Assistant.", isMain: true, action: open)
                    AssistantAction(title: "Not Now", detail: "Hide this suggestion for good.") { dismissed = true }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct AIAssistantView: View {
    @EnvironmentObject private var model: AppViewModel
    @AppStorage(AIAssistantSetup.enabledKey) private var enabled = false
    @AppStorage(AIAssistantSetup.errorKey) private var problem = ""
    @AppStorage(AIAssistantSetup.commandErrorKey) private var commandProblem = ""
    @State private var showSteps: Bool?
    @State private var wasUsed = false
    @State private var apps: [String] = []
    @State private var recent: [String] = []
    @State private var ready = false
    @State private var message = ""
    @State private var copied = ""
    private static let prompt = "What takes up the most space on this Mac?"
    private let examples = [
        ("Clean up my Mac", "Removes caches and old temporary files, then asks you about the rest."),
        ("What is slowing my Mac down?", "Lists what uses the most power and memory. Nothing is stopped until you say so."),
        (AIAssistantView.prompt, "Shows the biggest items that can go. Nothing is removed.")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("AI Assistant").font(.title.bold())
                Text("Ask your AI app to clean this Mac or find what slows it down. You say it in plain words, MacKit does the work safely.")
                if let showSteps {
                    if showSteps || current != nil {
                        Text(current.map { "Step \($0.rawValue) of 3" } ?? "All set").font(.caption)
                        ForEach(AIAssistantSetup.Step.allCases, id: \.self) { step in
                            row(step)
                        }
                    } else {
                        Text("MacKit is on for \(apps.formatted(.list(type: .and))).").bold()
                    }
                }
                if enabled && !problem.isEmpty { Text(problem).bold().textSelection(.enabled) }
                if finished {
                    if !commandProblem.isEmpty { Text(commandProblem).bold().textSelection(.enabled) }
                    Text("Start a new chat in \(apps.formatted(.list(type: .or))) and say:").bold()
                    ForEach(examples, id: \.0) { prompt, detail in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(prompt).bold()
                                Spacer()
                                Button(copied == prompt ? "Copied" : "Copy") { copy(prompt) }
                                .buttonStyle(.plain).foregroundStyle(Color.accentColor).bold()
                                .accessibilityLabel("Copy \(prompt)")
                            }
                            Text(detail).font(.caption)
                        }
                    }
                }
                if enabled {
                    AssistantAction(title: "Turn Off", detail: "Your AI apps can no longer use MacKit. Nothing else changes.") {
                        Task {
                            await Task.detached { AIAssistantSetup().update(false) }.value
                            if !copied.isEmpty { copied = "" }
                        }
                    }
                }
                AssistantAction(title: "Save a Copy", detail: "For AI apps that are not listed here.") {
                    Task {
                        do {
                            let copy = try await Task.detached { try AIAssistantSetup().saveCopy() }.value
                            NSWorkspace.shared.activateFileViewerSelecting([copy])
                            message = ""
                        } catch { message = "MacKit couldn’t save a copy in Downloads. Check that you can add files there." }
                    }
                }
                if finished {
                    if ready {
                        Text("You can also type mackit in Terminal.")
                    } else {
                        AssistantAction(title: "Allow in Terminal", detail: "macOS asks for your password once. Only needed if you want to type mackit yourself.") {
                            Task {
                                do {
                                    try await Task.detached { try AIAssistantSetup().allowTyping() }.value
                                    ready = true
                                    message = ""
                                } catch { message = error.localizedDescription }
                            }
                        }
                    }
                }
                if !message.isEmpty { Text(message).bold() }
                Text("What stays safe").font(.title3.bold())
                Text("MacKit never removes sign-ins, personal files or code saved in git. If it’s unclear whether something can go, MacKit moves it to the Trash only after you pick it. MacKit never stops macOS or other people’s processes.")
                if finished {
                    Text("Recent activity").font(.title3.bold())
                    if recent.isEmpty { Text("Nothing yet. Everything your AI cleans or stops appears here.") }
                    ForEach(recent.indices, id: \.self) { Text(recent[$0]) }
                }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(28)
        }
        .frame(maxWidth: .infinity)
        .task { await refresh() }
        .onChange(of: current) { _, step in
            if step != nil && showSteps == false { showSteps = true }
        }
    }

    private var current: AIAssistantSetup.Step? {
        AIAssistantSetup.currentStep(enabled: enabled && !apps.isEmpty, hasAccess: model.hasFullDiskAccess, wasUsed: wasUsed)
    }

    private var finished: Bool { showSteps != nil && current == nil }

    private func row(_ step: AIAssistantSetup.Step) -> some View {
        let active = current == step
        let done = switch step {
        case .connect: enabled && !apps.isEmpty
        case .access: model.hasFullDiskAccess
        case .ask: wasUsed
        }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: active ? 10 : 4) {
                Text(step.title).bold(active)
                    .accessibilityValue(done ? "Done" : active ? "Current step" : "Not done")
                if active {
                    instructions(step)
                } else if done {
                    switch step {
                    case .connect: Text("Works in \(apps.formatted(.list(type: .and))).").font(.caption)
                    case .access: Text("MacKit can see your whole disk.").font(.caption)
                    case .ask: Text("It works. MacKit got its first request.").font(.caption)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, active ? 16 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(active ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func instructions(_ step: AIAssistantSetup.Step) -> some View {
        switch step {
        case .connect:
            if apps.isEmpty {
                Text("No AI app found yet. MacKit works with Claude Code, Codex, Gemini CLI and GitHub Copilot. This page continues automatically when you install one.")
            } else {
                Text("Found on this Mac: \(apps.formatted(.list(type: .and))).")
                if !problem.isEmpty { Text(problem).bold().textSelection(.enabled) }
                AssistantAction(title: "Turn On", detail: "You can turn it off here at any time.", isMain: true) {
                    Task.detached { AIAssistantSetup().update(true) }
                }
            }
        case .access:
            Text("Turn on \(AppIdentity.installedName) in the list that opens.")
            AssistantAction(title: "Open System Settings", detail: "macOS may ask to quit MacKit. Say yes, this page opens again by itself.", isMain: true) {
                UserDefaults.standard.set(true, forKey: AIAssistantSetup.returnKey)
                PermissionView.openSettings()
            }
            AssistantAction(title: "Quit & Reopen", detail: "Use this if the switch is on but nothing changes here.") {
                UserDefaults.standard.set(true, forKey: AIAssistantSetup.returnKey)
                PermissionView.relaunch()
            }
        case .ask:
            let didCopy = copied == Self.prompt
            Text("Start a new chat in \(apps.formatted(.list(type: .or))) and paste this:")
            Text(Self.prompt).bold().textSelection(.enabled)
            AssistantAction(title: didCopy ? "Copied" : "Copy", detail: didCopy ? "Paste it in a new chat. This page tells you when MacKit gets the request." : "This only looks. Nothing is removed.", isMain: true) {
                copy(Self.prompt)
            }
        }
    }

    private func copy(_ prompt: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(prompt, forType: .string), copied != prompt { copied = prompt }
    }

    private func refresh() async {
        let terminal = await Task.detached { AIAssistantSetup().ready }.value
        guard !Task.isCancelled else { return }
        if ready != terminal { ready = terminal }
        var historyDate: Date?
        while !Task.isCancelled {
            let (found, access, used, date, rows) = await Task.detached { [historyDate, recent, apps, enabled] in
                let setup = AIAssistantSetup()
                let found = setup.apps
                if enabled && !found.isEmpty && found != apps {
                    setup.update(true, refreshing: true)
                }
                let date = try? FileManager.default.attributesOfItem(atPath: CleanHistory.defaultFile.path)[.modificationDate] as? Date
                let rows = date == historyDate ? recent : CleanHistory.recent()
                return (found, AppViewModel.probeFullDiskAccess(), CleanHistory.wasUsed(recent: rows), date, rows)
            }.value
            guard !Task.isCancelled else { return }
            historyDate = date
            if apps != found { apps = found }
            if recent != rows { recent = rows }
            if wasUsed != used { wasUsed = used }
            if access != model.hasFullDiskAccess { model.checkPermission(probed: access) }
            if access && AIAssistantSetup.consumeReturn() { MainWindowController.show() }
            if showSteps == nil { showSteps = current != nil }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

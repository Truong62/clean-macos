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
            Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AssistantPanel<Content: View>: View {
    var title = ""
    var detail = ""
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !title.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.title3.bold())
                    if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct AssistantFact: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).bold()
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct AssistantPrompt: View {
    let icon: String
    let title: String
    let detail: String
    let isCopied: Bool
    let copy: () -> Void

    var body: some View {
        Button(action: copy) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor).frame(height: 26)
                Text(title).bold().padding(.top, 4)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 10)
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    .bold().foregroundStyle(Color.accentColor)
            }
            .multilineTextAlignment(.leading)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.accentColor.opacity(isCopied ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(isCopied ? "Copied" : "Copy") \(title)")
        .accessibilityHint(detail)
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
    @State private var recent: [CleanActivity] = []
    @State private var ready = false
    @State private var message = ""
    @State private var copied = ""
    private static let prompt = "What takes up the most space on this Mac?"
    private let examples = [
        ("internaldrive", "Clean up my Mac", "Removes caches and old temporary files, then asks you about the rest."),
        ("gauge.with.dots.needle.67percent", "What is slowing my Mac down?", "Lists what uses the most power and memory. Nothing is stopped until you say so."),
        ("chart.bar.fill", AIAssistantView.prompt, "Shows the biggest items that can go. Nothing is removed.")
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                if enabled && !problem.isEmpty { warning(problem) }
                if finished && !commandProblem.isEmpty { warning(commandProblem) }
                if showSteps != nil, let current {
                    AssistantPanel(title: "Step \(current.rawValue) of 3", detail: "The page moves on by itself.") {
                        VStack(spacing: 8) {
                            ForEach(AIAssistantSetup.Step.allCases, id: \.self) { row($0) }
                        }
                    }
                } else if showSteps == true {
                    AssistantPanel {
                        AssistantFact(icon: "checkmark.circle.fill", title: "All set", detail: "It works. MacKit got its first request.")
                    }
                }
                if finished { prompts }
                HStack(alignment: .top, spacing: 16) {
                    safety
                    if finished { activity }
                }
                .fixedSize(horizontal: false, vertical: true)
                more
            }
            .padding(20)
            .frame(maxWidth: 920)
        }
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await refresh() }
        .onChange(of: current) { _, step in
            if step != nil && showSteps == false { showSteps = true }
        }
    }

    private var header: some View {
        AssistantPanel {
            HStack(spacing: 14) {
                Image(systemName: "bubble.left.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 46, height: 46).background(Color.accentColor, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("AI Assistant").font(.title2.bold())
                    Text(finished ? "On for \(apps.formatted(.list(type: .and)))" : "Your AI app cleans this Mac and finds what slows it down.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if enabled {
                        Text("Turn this off to stop your AI apps from using MacKit. Nothing else changes.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 16)
                if enabled {
                    Toggle("Let AI apps use MacKit", isOn: Binding(get: { enabled }, set: { isOn in
                        Task.detached { AIAssistantSetup().update(isOn) }
                        if !isOn { copied = "" }
                    }))
                    .toggleStyle(.switch).labelsHidden()
                }
            }
        }
    }

    private var prompts: some View {
        AssistantPanel(title: "What you can ask", detail: "Click one to copy it, then paste it in a new chat. Your own words work too.") {
            HStack(alignment: .top, spacing: 12) {
                ForEach(examples, id: \.1) { icon, prompt, detail in
                    AssistantPrompt(icon: icon, title: prompt, detail: detail, isCopied: copied == prompt) { copy(prompt) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var safety: some View {
        AssistantPanel(title: "What stays safe") {
            AssistantFact(icon: "lock.fill", title: "Your things stay", detail: "Sign-ins, personal files and code saved in git are never removed.")
            AssistantFact(icon: "trash.fill", title: "You decide when it’s unclear", detail: "Those items move to the Trash, and only after you pick them.")
            AssistantFact(icon: "gearshape.fill", title: "macOS keeps running", detail: "MacKit never stops macOS or other people’s processes.")
        }
    }

    private var activity: some View {
        AssistantPanel(title: "Recent activity") {
            if recent.isEmpty {
                Text("Nothing yet. Everything your AI cleans or stops appears here.").font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(recent.prefix(3).indices, id: \.self) { index in
                AssistantFact(icon: "checkmark.circle.fill", title: recent[index].result.prefix(1).uppercased() + recent[index].result.dropFirst(),
                              detail: recent[index].detail)
            }
        }
    }

    private var more: some View {
        AssistantPanel(title: "More ways to use it") {
            HStack(alignment: .top, spacing: 32) {
                AssistantAction(title: "Save a Copy", detail: "For AI apps that MacKit doesn’t find by itself.") {
                    Task {
                        do {
                            let copy = try await Task.detached { try AIAssistantSetup().saveCopy() }.value
                            NSWorkspace.shared.activateFileViewerSelecting([copy])
                            message = ""
                        } catch { message = "MacKit couldn’t save a copy in Downloads. Check that you can add files there." }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if finished {
                    Group {
                        if ready {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Type mackit in Terminal").bold()
                                Text("Opens a menu to clean and check this Mac yourself.").font(.subheadline).foregroundStyle(.secondary)
                            }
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !message.isEmpty { Text(message).bold() }
        }
    }

    private func warning(_ text: String) -> some View {
        AssistantPanel {
            Label(text, systemImage: "exclamationmark.triangle.fill").bold().textSelection(.enabled)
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
                    case .connect: Text("Works in \(apps.formatted(.list(type: .and))).").font(.subheadline).foregroundStyle(.secondary)
                    case .access: Text("MacKit can see your whole disk.").font(.subheadline).foregroundStyle(.secondary)
                    case .ask: Text("It works. MacKit got its first request.").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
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

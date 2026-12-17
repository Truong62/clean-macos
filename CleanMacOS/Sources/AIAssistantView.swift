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
    let open: () -> Void
    @AppStorage(AIAssistantSetup.enabledKey) private var enabled = false
    @AppStorage("aiAssistant.dismissed") private var dismissed = false
    let firstApp: String

    var body: some View {
        if !enabled, !dismissed {
            VStack(alignment: .leading, spacing: 10) {
                Text("You use \(firstApp). Let it look after this Mac.").bold()
                Text("Ask it to clean up or to find what slows your Mac down.")
                HStack(alignment: .top, spacing: 32) {
                    AssistantAction(title: "Set Up", detail: "Open AI Assistant.", isMain: true, action: open)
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
    @State private var apps: [String] = []
    @State private var recent: [String] = []
    @State private var ready = false
    @State private var message = ""
    @State private var copied = ""
    private let examples = [
        ("Clean up my Mac", "Removes caches and old temporary files, then asks you about the rest."),
        ("What is slowing my Mac down?", "Lists what uses the most power and memory. Nothing is stopped until you say so."),
        ("What takes up the most space on this Mac?", "Shows the biggest items that can go. Nothing is removed.")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("AI Assistant").font(.title.bold())
                Text("Ask your AI app to clean this Mac or find what slows it down. You say it in plain words, MacKit does the work safely.")
                if !commandProblem.isEmpty { Text(commandProblem).bold().textSelection(.enabled) }
                if !problem.isEmpty { Text(problem).bold().textSelection(.enabled) }
                if apps.isEmpty {
                    Text("No AI app found yet. MacKit works with Claude Code, Codex, Gemini CLI and GitHub Copilot. Install one, then come back to this page.")
                } else if enabled {
                    Text("Start a new chat in \(apps.formatted(.list(type: .or))) and say:").bold()
                    ForEach(examples, id: \.0) { prompt, detail in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(prompt).bold()
                                Spacer()
                                Button(copied == prompt ? "Copied" : "Copy") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(prompt, forType: .string)
                                    copied = prompt
                                }
                                .buttonStyle(.plain).foregroundStyle(Color.accentColor).bold()
                                .accessibilityLabel("Copy \(prompt)")
                            }
                            Text(detail).font(.caption)
                        }
                    }
                }
                if enabled {
                    AssistantAction(title: "Turn Off", detail: "Your AI apps can no longer use MacKit. Nothing else changes.") {
                        AIAssistantSetup().update(false)
                    }
                } else if !apps.isEmpty {
                    Text("Found on this Mac: \(apps.joined(separator: ", "))").bold()
                    AssistantAction(title: "Turn On", detail: "Adds MacKit to your AI apps. You can turn it off here at any time.", isMain: true) {
                        Task { await model.withFullDiskAccess { AIAssistantSetup().update(true) } }
                    }
                }
                AssistantAction(title: "Save a Copy", detail: "For AI apps that are not listed here.") {
                    do {
                        let copy = try AIAssistantSetup().saveCopy()
                        NSWorkspace.shared.activateFileViewerSelecting([copy])
                        message = ""
                    } catch { message = "MacKit couldn’t save a copy in Downloads. Check that you can add files there." }
                }
                if ready {
                    Text("You can also type mackit in Terminal.")
                } else {
                    AssistantAction(title: "Allow in Terminal", detail: "macOS asks for your password once. Only needed if you want to type mackit yourself.") {
                        do {
                            try AIAssistantSetup().allowTyping()
                            ready = true
                            message = ""
                        } catch { message = error.localizedDescription }
                    }
                }
                if !message.isEmpty { Text(message).bold() }
                Text("What stays safe").font(.title3.bold())
                Text("MacKit never removes sign-ins, personal files or code saved in git. If it’s unclear whether something can go, MacKit moves it to the Trash only after you pick it. MacKit never stops macOS or other people’s processes.")
                Text("Recent activity").font(.title3.bold())
                if recent.isEmpty { Text("Nothing yet. Everything your AI cleans or stops appears here.") }
                ForEach(recent.indices, id: \.self) { Text(recent[$0]) }
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(28)
        }
        .frame(maxWidth: .infinity)
        .task {
            let setup = AIAssistantSetup()
            apps = setup.apps
            ready = setup.ready
            recent = await Task.detached { CleanHistory.recent() }.value
        }
    }
}

import AppKit
import SwiftUI

@MainActor
final class CleanSpecializedModel: ObservableObject {
    @Published var worktrees: [CleanWorktreeCandidate] = []
    @Published var projects: [ClaudeProject] = []
    @Published var models: [CleanAIModelCandidate] = []
    @Published var systemItems: [CleanSystemItem] = []
    @Published var busy = false
    @Published var status = "Choose a scan. Nothing is selected automatically."
    @Published var scanned = false

    func scan(_ section: CleanSection) async {
        guard !busy else { return }
        busy = true
        scanned = false
        status = "Checking current storage and usage…"
        switch section {
        case .worktrees:
            (worktrees, projects) = await Task.detached {
                let open = OpenFiles.paths()
                return (CleanWorktrees.scan(openPaths: open), ClaudeProjects.scan(openPaths: open))
            }.value
        case .models:
            models = await Task.detached { CleanAIModels.scan() }.value
        case .system:
            systemItems = await Task.detached { CleanSystemStorage().scan() }.value
        default: break
        }
        scanned = true
        busy = false
        status = "Scan finished. Review each item before removing it."
    }

    func remove(_ target: CleanReviewTarget) async {
        guard !busy else { return }
        busy = true
        status = "Checking the selected item again…"
        switch target {
        case .worktree(let item):
            let result = await Task.detached { CleanWorktrees.remove(item) }.value
            status = result.errors.isEmpty ? "Moved the reviewed worktree to Trash. Its branch is kept." : result.errors.joined(separator: "\n")
            if result.success { worktrees.removeAll { $0.id == item.id } }
        case .project(let item):
            let result = await Task.detached { ClaudeProjects.remove(item) }.value
            status = result.errors.isEmpty ? "Moved the chat history to Trash." : result.errors.joined(separator: "\n")
            if result.success { projects.removeAll { $0.id == item.id } }
        case .model(let item):
            let result = await Task.detached { CleanAIModels.remove(item) }.value
            status = result.errors.isEmpty ? "Moved model files to Trash. Shared files are kept." : result.errors.joined(separator: "\n")
            if result.success { models.removeAll { $0.id == item.id } }
        case .system(let item):
            do {
                try await Task.detached { try CleanSystemStorage().remove(item) }.value
                systemItems.removeAll { $0.id == item.id }
                status = "The system confirmed removal. This action does not use Trash."
            } catch { status = error.localizedDescription }
        }
        busy = false
    }
}

enum CleanSection: String, CaseIterable, Identifiable {
    case caches = "Caches"
    case worktrees = "Worktrees"
    case models = "AI models"
    case files = "Large files"
    case apps = "Applications"
    case system = "System storage"
    var id: String { rawValue }
    var explanation: String {
        switch self {
        case .caches: "Review caches and rebuildable project files. Trash does not immediately free disk space."
        case .worktrees: "Extra Git worktrees and Claude Code chat history. Active sessions, local changes and ignored files keep a worktree protected."
        case .models: "Review downloaded models. Shared files are checked again before removal."
        case .files: "Compare duplicates, verify a move to another drive, or keep a synced file only in iCloud."
        case .apps: "Review an application's files. Shared data and running applications stay protected."
        case .system: "Review system-managed storage. Removal is permanent and checked against fresh system state."
        }
    }
}

enum CleanReviewTarget: Identifiable {
    case worktree(CleanWorktreeCandidate)
    case project(ClaudeProject)
    case model(CleanAIModelCandidate)
    case system(CleanSystemItem)
    var id: String {
        switch self {
        case .worktree(let item): "worktree:" + item.path
        case .project(let item): "project:" + item.id
        case .model(let item): "model:" + item.path
        case .system(let item): "system:" + item.id
        }
    }
    var message: String {
        switch self {
        case .worktree(let item): "Move \(item.path) to Trash after checking Git and running processes again? The branch is kept. Recovery requires manually restoring both the worktree to \(item.path) and its Git metadata to \(item.metadata.path)."
        case .project(let item): "Move the Claude Code chat history and memory for \(item.artifact.name) to Trash? Claude Code can no longer resume these chats. You can put the folder back from Trash."
        case .model(let item): "Move \(item.name) to Trash? The model may need to be downloaded again. Files referenced by retained models are kept."
        case .system(let item): "Permanently remove \(item.name)? \(item.detail) This does not use Trash and cannot be undone here."
        }
    }
}

struct CleanSpecializedView: View {
    let section: CleanSection
    @EnvironmentObject private var app: AppViewModel
    @StateObject private var model = CleanSpecializedModel()
    @State private var pending: CleanReviewTarget?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PagePanel(title: section.rawValue, detail: section.explanation, fills: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        Button(model.busy ? "Checking…" : model.scanned ? "Scan again" : "Scan") {
                            Task {
                                await app.withFullDiskAccess {
                                    guard !app.isCleaning, !app.isScanning else { return }
                                    app.isScanning = true
                                    defer { app.isScanning = false }
                                    await model.scan(section)
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(model.busy || app.isCleaning || app.isScanning)
                        Text(section == .worktrees ? "Checks every Git project in your home folder and every project in ~/.claude/projects. Nothing is selected automatically." : "Scanning never removes files. Each action needs confirmation.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if model.scanned || model.busy {
                        Text(model.status).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if model.scanned { results }
            }
        }
        .alert("Review removal", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { target in
            Button("Cancel", role: .cancel) { pending = nil }
            Button("Remove", role: .destructive) {
                pending = nil
                Task {
                    guard !app.isCleaning, !app.isScanning else { return }
                    app.isCleaning = true
                    defer { app.isCleaning = false; app.refreshDiskInfo() }
                    await model.remove(target)
                }
            }
        } message: { target in Text(target.message) }
    }

    @ViewBuilder private var results: some View {
        switch section {
        case .worktrees:
            PagePanel(title: "Git worktrees", detail: model.worktrees.isEmpty
                ? "None found. Every Git project in your home folder was checked, including worktrees made by Claude Code, Codex and Orca."
                : "\(model.worktrees.count) found in your home folder, including worktrees made by Claude Code, Codex and Orca.", fills: false) {
                rows {
                    ForEach(model.worktrees) { item in
                        row(item.name, detail: item.path, size: item.size, blocked: item.blockedReason, target: .worktree(item))
                    }
                }
            }
            if !model.projects.isEmpty {
                PagePanel(title: "Claude Code projects", detail: "\(model.projects.count == 1 ? "1 project" : "\(model.projects.count) projects"), \(formatBytes(model.projects.reduce(0) { $0 + $1.artifact.size })) of chat history. A removed project can no longer be resumed in Claude Code. Projects used in the last day are kept.", fills: false) {
                    rows {
                        ForEach(model.projects) { item in
                            row(item.artifact.name, detail: item.detail, size: item.artifact.size, blocked: item.blockedReason, target: .project(item))
                        }
                    }
                }
            }
        case .models:
            PagePanel(title: "Downloaded models", detail: model.models.isEmpty ? "None found. Protected or unsupported storage is kept." : "Shared files are checked again before removal.", fills: false) {
                rows {
                    ForEach(model.models) { item in
                        row(item.name, detail: item.path, size: item.size, blocked: item.blockedReason, target: .model(item))
                    }
                }
            }
        default:
            PagePanel(title: "System-managed storage", detail: model.systemItems.isEmpty ? "Nothing found. Protected or unsupported storage is kept." : "Removal is permanent and checked against fresh system state.", fills: false) {
                rows {
                    ForEach(model.systemItems) { item in
                        row(item.name, detail: item.detail, size: nil, blocked: nil, target: .system(item))
                    }
                }
            }
        }
    }

    private func rows<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        LazyVStack(alignment: .leading, spacing: 8) { content() }
    }

    private func row(_ name: String, detail: String, size: Int64?, blocked: String?, target: CleanReviewTarget) -> some View {
        ItemRow(title: name, detail: detail,
                note: blocked ?? (section == .system ? "Permanent removal. The system is checked again first." : "Moves to Trash after a fresh safety check."),
                noteIcon: blocked == nil ? "trash" : "lock.fill") {
            EmptyView()
        } trailing: {
            if let size { Text(formatBytes(size)).bold() }
            if blocked == nil {
                Button("Review removal") { pending = target }
                    .disabled(model.busy || app.isCleaning || app.isScanning)
            }
        }
    }
}

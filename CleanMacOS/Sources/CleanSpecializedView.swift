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
        VStack(alignment: .leading, spacing: 16) {
            Button(model.busy ? "Working…" : "Scan \(section.rawValue.lowercased())") {
                Task {
                    await app.withFullDiskAccess {
                        guard !app.isCleaning, !app.isScanning else { return }
                        app.isScanning = true
                        defer { app.isScanning = false }
                        await model.scan(section)
                    }
                }
            }
            .disabled(model.busy || app.isCleaning || app.isScanning)
            Text(section == .worktrees ? "Checks every Git project in your home folder and every project in ~/.claude/projects. Nothing is selected automatically." : "Scanning never removes files. Each action needs confirmation.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if section == .worktrees {
                        if model.scanned {
                            heading("Git worktrees", model.worktrees.isEmpty
                                ? "None found. Every Git project in your home folder was checked, including worktrees made by Claude Code, Codex and Orca."
                                : "Found in your home folder, including worktrees made by Claude Code, Codex and Orca.")
                        }
                        ForEach(model.worktrees) { item in
                            row(item.name, detail: item.path, size: item.size, blocked: item.blockedReason, target: .worktree(item))
                        }
                        if !model.projects.isEmpty {
                            heading("Claude Code projects", "\(model.projects.count) projects, \(formatBytes(model.projects.reduce(0) { $0 + $1.artifact.size })) of chat history. A removed project can no longer be resumed in Claude Code. Projects used in the last day are kept.")
                                .padding(.top, 8)
                        }
                        ForEach(model.projects) { item in
                            row(item.artifact.name, detail: item.detail, size: item.artifact.size, blocked: item.blockedReason, target: .project(item))
                        }
                    } else if section == .models {
                        ForEach(model.models) { item in
                            row(item.name, detail: item.path, size: item.size, blocked: item.blockedReason, target: .model(item))
                        }
                    } else {
                        ForEach(model.systemItems) { item in
                            row(item.name, detail: item.detail, size: nil, blocked: nil, target: .system(item))
                        }
                    }
                    if model.scanned && isEmpty {
                        Text("No eligible items found.").font(.system(size: 14, weight: .bold))
                        Text("Protected or unsupported storage is kept.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            }
            Text(model.status).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .font(.system(size: 14))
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

    private var isEmpty: Bool {
        switch section {
        case .worktrees: false
        case .models: model.models.isEmpty
        default: model.systemItems.isEmpty
        }
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 18, weight: .bold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private func row(_ name: String, detail: String, size: Int64?, blocked: String?, target: CleanReviewTarget) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name).fontWeight(.bold)
                Spacer()
                if let size { Text(formatBytes(size)) }
                Button("Review removal") { pending = target }
                    .disabled(blocked != nil || model.busy || app.isCleaning || app.isScanning)
            }
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
            Text(blocked ?? (section == .system ? "Permanent removal. The system is checked again before continuing." : "Moves to Trash after a fresh safety check. Space remains used until Trash is emptied."))
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}

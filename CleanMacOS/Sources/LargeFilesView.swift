import AppKit
import SwiftUI

enum AgeFilter: String, CaseIterable, Identifiable {
    case any, month, sixMonths, year
    var id: String { rawValue }
    var label: String {
        switch self {
        case .any: "Any age"
        case .month: "Older than 1 month"
        case .sixMonths: "Older than 6 months"
        case .year: "Older than 1 year"
        }
    }
    var cutoff: Date? {
        switch self {
        case .any: nil
        case .month: Calendar.current.date(byAdding: .month, value: -1, to: Date())
        case .sixMonths: Calendar.current.date(byAdding: .month, value: -6, to: Date())
        case .year: Calendar.current.date(byAdding: .year, value: -1, to: Date())
        }
    }
}

@MainActor
final class LargeFilesViewModel: ObservableObject {
    @Published var root = FileManager.default.homeDirectoryForCurrentUser.path
    @Published var files: [LargeFile] = []
    @Published var selected: Set<LargeFile.ID> = []
    @Published var isScanning = false
    @Published var isDeleting = false
    @Published var status = "Choose a folder, then scan. Nothing is selected automatically."
    @Published var minSizeMB = 50
    @Published var ageFilter: AgeFilter = .any
    @Published var includeLibrary = false
    @Published var showConfirm = false
    @Published var duplicatePaths: Set<String> = []
    @Published var duplicatesOnly = false
    private let service = LargeFilesService()
    private let cleaner = CleanerService()
    var selectedSize: Int64 { files.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.size } }
    var canDelete: Bool { !selected.isEmpty && !isDeleting && !isScanning }
    var visible: [LargeFile] { files.filter { !duplicatesOnly || duplicatePaths.contains($0.path) } }

    func scan() async {
        guard !isScanning, !isDeleting else { return }
        isScanning = true
        defer { isScanning = false }
        selected = []
        duplicatePaths = []
        duplicatesOnly = false
        status = "Scanning \(root)…"
        let minBytes = Int64(minSizeMB) * 1_048_576
        let cutoff = ageFilter.cutoff
        let root = self.root
        let excludeLibrary = !includeLibrary
        files = await Task.detached { [service] in
            service.scan(root: root, minBytes: minBytes, olderThan: cutoff, excludeLibrary: excludeLibrary)
        }.value
        status = "\(files.count) files found. Review the contents before choosing an action."
    }

    func findDuplicates() async {
        guard !isScanning, !isDeleting else { return }
        isScanning = true
        defer { isScanning = false }
        let paths = files.map(\.path)
        do {
            let groups = try await Task.detached { try CleanFileActions.duplicateGroups(paths: paths) }.value
            duplicatePaths = Set(groups.flatMap { $0 })
            duplicatesOnly = !groups.isEmpty
            selected = []
            status = "\(groups.count) duplicate groups found. Keep at least one copy of each file. No copies are selected automatically."
        } catch { status = error.localizedDescription }
    }

    func delete() async {
        guard canDelete else { return }
        isDeleting = true
        defer { isDeleting = false }
        let chosen = files.filter { selected.contains($0.id) }
        let result = await Task.detached { [cleaner] in
            var artifacts: [Artifact] = []
            var failures: [String] = []
            for file in chosen {
                do {
                    guard let identity = file.identity else { throw CleanFileActionError(message: "Scan this file again before removing it.") }
                    let artifact = Artifact(path: file.path, name: file.name, size: file.size, category: .personal,
                                            description: "Selected large file", needsSudo: false)
                    try identity.validate(URL(fileURLWithPath: file.path))
                    artifacts.append(artifact)
                } catch { failures.append("\(file.name): \(error.localizedDescription)") }
            }
            return (cleaner.moveToTrash(artifacts), failures)
        }.value
        let trashed = Set(result.0.deleted.filter(\.success).map(\.path))
        files.removeAll { trashed.contains($0.path) }
        selected = []
        let errors = result.1 + result.0.deleted.compactMap(\.error)
        status = "\(result.0.okCount) files moved to Trash. " + (errors.isEmpty ? "Disk space is still used until Trash is emptied." : errors.joined(separator: "\n"))
    }

    func move(_ file: LargeFile, to directory: URL) async {
        guard !isDeleting, !isScanning else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            guard let identity = file.identity else { throw CleanFileActionError(message: "Scan again before moving this file.") }
            let destination = try await Task.detached {
                try CleanFileActions.moveVerified(source: URL(fileURLWithPath: file.path), destinationDirectory: directory, expected: identity)
            }.value
            files.removeAll { $0.id == file.id }
            selected.remove(file.id)
            status = "Verified copy saved to \(destination.path). The original is in Trash."
        } catch { status = error.localizedDescription }
    }

    func evict(_ file: LargeFile) async {
        guard !isDeleting, !isScanning else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            guard let identity = file.identity else { throw CleanFileActionError(message: "Scan again before removing this download.") }
            try await Task.detached { try CleanFileActions.evictLocalDownload(at: URL(fileURLWithPath: file.path), expected: identity) }.value
            files.removeAll { $0.id == file.id }
            selected.remove(file.id)
            status = "Requested removal of the local download. The cloud copy stays; macOS may reclaim space later."
        } catch { status = error.localizedDescription }
    }

    func toggle(_ file: LargeFile) {
        if selected.contains(file.id) { selected.remove(file.id) } else { selected.insert(file.id) }
    }
}

struct LargeFilesView: View {
    @StateObject private var vm = LargeFilesViewModel()
    @EnvironmentObject private var app: AppViewModel
    @State private var cloudFile: LargeFile?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PagePanel(title: "Large files", detail: CleanSection.files.explanation, fills: false) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        SearchBox(prompt: "Folder to scan", text: $vm.root, icon: "folder")
                        Picker("Minimum", selection: $vm.minSizeMB) {
                            Text("10 MB").tag(10)
                            Text("50 MB").tag(50)
                            Text("100 MB").tag(100)
                            Text("500 MB").tag(500)
                        }
                        .fixedSize()
                        Picker("Age", selection: $vm.ageFilter) { ForEach(AgeFilter.allCases) { Text($0.label).tag($0) } }
                            .fixedSize()
                        Button("Scan") { Task { await app.withFullDiskAccess { await perform { await vm.scan() } } } }
                            .buttonStyle(.borderedProminent).disabled(busy)
                    }
                    Toggle("Include Library", isOn: $vm.includeLibrary).toggleStyle(.checkbox)
                    Text("Only the chosen folder is scanned. Use your iCloud Drive folder to review local downloads.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            PagePanel(title: "Files", detail: vm.files.isEmpty
                      ? (vm.isScanning ? "Scanning…" : vm.status)
                      : "\(vm.visible.count == 1 ? "1 file" : "\(vm.visible.count) files"). Duplicate results compare file contents and never choose which copy to remove.", fills: !vm.files.isEmpty) {
                if !vm.files.isEmpty {
                    HStack(spacing: 10) {
                        Button("Compare duplicates") { Task { await perform { await vm.findDuplicates() } } }.disabled(busy)
                        Toggle("Duplicates only", isOn: $vm.duplicatesOnly).toggleStyle(.checkbox).disabled(vm.duplicatePaths.isEmpty)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(vm.visible) { file in
                                ItemRow(title: file.name, detail: file.path,
                                        note: vm.duplicatePaths.contains(file.path) ? "Matching content found. Keep a copy before removing another." : "Checked again before it goes to Trash.",
                                        noteIcon: vm.duplicatePaths.contains(file.path) ? "doc.on.doc" : "checkmark.shield") {
                                    Toggle("Select \(file.name)", isOn: Binding(get: { vm.selected.contains(file.id) }, set: { _ in vm.toggle(file) }))
                                        .labelsHidden().toggleStyle(.checkbox).disabled(busy)
                                } trailing: {
                                    Text(file.sizeHuman).bold()
                                    Menu("Actions") {
                                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)]) }
                                        Button("Move to another drive…") { chooseDestination(file) }
                                        Button("Keep only in iCloud…") { cloudFile = file }
                                    }
                                    .fixedSize().disabled(busy)
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(formatBytes(vm.selectedSize)) selected").bold()
                            Spacer()
                            Button("Move selected to Trash") { vm.showConfirm = true }
                                .buttonStyle(.borderedProminent).disabled(!vm.canDelete || busy)
                        }
                        Text("Moves are verified before the original goes to Trash. Trash still uses space until you empty it.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(vm.status).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .alert("Move selected files to Trash?", isPresented: $vm.showConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Move to Trash", role: .destructive) { Task { await perform { await vm.delete() } } }
        } message: { Text("Move \(vm.selected.count) files to Trash after checking them again. They still use disk space until Trash is emptied.") }
        .alert("Keep only in iCloud?", isPresented: Binding(get: { cloudFile != nil }, set: { if !$0 { cloudFile = nil } }), presenting: cloudFile) { file in
            Button("Cancel", role: .cancel) { cloudFile = nil }
            Button("Remove local download") { cloudFile = nil; Task { await perform { await vm.evict(file) } } }
        } message: { file in Text("Only the local download of \(file.name) is removed. The cloud copy stays. Opening it again needs a download.") }
    }

    private var busy: Bool { vm.isDeleting || vm.isScanning || app.isCleaning || app.isScanning }

    private func perform(_ work: () async -> Void) async {
        guard !app.isCleaning, !app.isScanning else { return }
        app.isCleaning = true
        defer { app.isCleaning = false; app.refreshDiskInfo() }
        await work()
    }

    private func chooseDestination(_ file: LargeFile) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Verify copy and move"
        panel.message = "Choose a folder on another local drive. The original goes to Trash only after the copy is verified."
        if panel.runModal() == .OK, let destination = panel.url {
            Task { await perform { await vm.move(file, to: destination) } }
        }
    }
}

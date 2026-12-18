import SwiftUI
import AppKit

@MainActor
final class UninstallViewModel: ObservableObject {
    @Published var apps: [InstalledApp] = []
    @Published var searchText = ""
    @Published var selectedApp: InstalledApp?
    @Published var leftovers: [Artifact] = []
    @Published var selectedLeftovers: Set<Artifact.ID> = []
    @Published var isLoadingApps = false
    @Published var isScanning = false
    @Published var isUninstalling = false
    @Published var statusMessage = ""
    @Published var showConfirmation = false

    private var selectionGeneration = UUID()
    private let service = UninstallerService()
    private let cleaner = CleanerService()

    var filteredApps: [InstalledApp] {
        guard !searchText.isEmpty else { return apps }
        let q = searchText.lowercased()
        return apps.filter { $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q) }
    }

    var totalSize: Int64 { leftovers.reduce(0) { $0 + $1.size } }
    var selectedSize: Int64 {
        leftovers.filter { selectedLeftovers.contains($0.id) }.reduce(0) { $0 + $1.size }
    }
    var canUninstall: Bool { !selectedLeftovers.isEmpty && !isUninstalling && !isScanning }

    func loadApps() async {
        isLoadingApps = true
        let found = await Task.detached { [service] in service.installedApps() }.value
        apps = found
        isLoadingApps = false
        statusMessage = "\(found.count) apps"
    }

    func select(_ app: InstalledApp) async {
        guard !isUninstalling else { return }
        let generation = UUID()
        selectionGeneration = generation
        selectedApp = app
        isScanning = true
        leftovers = []
        selectedLeftovers = []
        statusMessage = "Scanning \(app.name)..."

        let found = await Task.detached { [service] in service.leftovers(for: app) }.value
        guard selectionGeneration == generation, selectedApp?.id == app.id else { return }
        leftovers = found
        selectedLeftovers = Set(found.filter { $0.path == app.path }.map(\.id))
        isScanning = false
        statusMessage = "\(found.count) items — \(formatBytes(totalSize))"
    }

    func uninstall() async {
        guard let app = selectedApp else { return }
        let selected = leftovers.filter { selectedLeftovers.contains($0.id) }
        guard !selected.isEmpty, !isUninstalling, !isScanning else { return }
        isUninstalling = true
        defer { isUninstalling = false }
        statusMessage = "Checking app ownership and activity…"
        let result = await Task.detached { [cleaner] in
            CleanUninstallSafety.remove(app: app, selected: selected, cleaner: cleaner)
        }.value
        let completed = Set(result.deleted.filter(\.success).map(\.path))
        leftovers.removeAll { completed.contains($0.path) }
        selectedLeftovers = []
        apps = await Task.detached { [service] in service.installedApps() }.value
        if result.failCount > 0 {
            statusMessage = result.deleted.compactMap(\.error).joined(separator: "\n")
        } else {
            statusMessage = "Moved \(result.okCount) items to Trash (\(result.movedToTrashStr)). Trash still uses disk space."
            selectedApp = nil
        }
    }

    func toggle(_ artifact: Artifact) {
        if selectedLeftovers.contains(artifact.id) {
            selectedLeftovers.remove(artifact.id)
        } else {
            selectedLeftovers.insert(artifact.id)
        }
    }
}

struct UninstallView: View {
    @StateObject private var vm = UninstallViewModel()
    @EnvironmentObject private var appState: AppViewModel

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                TextField("Search applications", text: $vm.searchText).textFieldStyle(.roundedBorder)
                Text("Choose an app to inspect its files.").font(.system(size: 12)).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(vm.filteredApps) { app in
                            Button {
                                Task { await vm.select(app) }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 24, height: 24)
                                    Text(app.name).fontWeight(vm.selectedApp?.id == app.id ? .bold : .regular)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(vm.isUninstalling || appState.isCleaning)
                        }
                    }
                }
                Button("Refresh applications") { Task { await vm.loadApps() } }
                    .disabled(vm.isUninstalling || vm.isLoadingApps)
            }.frame(minWidth: 180, idealWidth: 220, maxWidth: 260)
            VStack(alignment: .leading, spacing: 12) {
                if let app = vm.selectedApp {
                    Text(app.name).font(.system(size: 18, weight: .bold))
                    Text(app.bundleID).font(.system(size: 12)).foregroundStyle(.secondary)
                    Text("Only the app bundle is selected initially. Choose support files individually; shared or running data is kept.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(vm.leftovers) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Toggle(item.description, isOn: Binding(get: { vm.selectedLeftovers.contains(item.id) }, set: { _ in vm.toggle(item) }))
                                            .toggleStyle(.checkbox).fontWeight(.bold).disabled(vm.isUninstalling || vm.isScanning)
                                        Spacer()
                                        Text(item.sizeHuman)
                                    }
                                    Text(item.path).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                                    Text("Moves to Trash only if ownership and current activity can be verified.")
                                        .font(.system(size: 12)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Button("Review uninstall") { vm.showConfirmation = true }
                        .disabled(!vm.canUninstall || appState.isCleaning || appState.isScanning)
                } else {
                    Text("Choose an application").font(.system(size: 18, weight: .bold))
                    Text("MacKit checks known application files. It does not remove shared containers or unknown support data.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                }
                Text(vm.statusMessage).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .font(.system(size: 14))
        .padding(12)
        .task { if vm.apps.isEmpty { await vm.loadApps() } }
        .alert("Uninstall \(vm.selectedApp?.name ?? "app")?", isPresented: $vm.showConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Move to Trash", role: .destructive) {
                Task {
                    guard !appState.isCleaning, !appState.isScanning else { return }
                    appState.isCleaning = true
                    defer { appState.isCleaning = false; appState.refreshDiskInfo() }
                    await vm.uninstall()
                }
            }
        } message: {
            Text("Move \(vm.selectedLeftovers.count) selected items (\(formatBytes(vm.selectedSize))) to Trash. The app is checked first; shared or active data is kept. Trash still uses disk space.")
        }
    }
}

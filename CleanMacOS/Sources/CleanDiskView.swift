import AppKit
import SwiftUI

struct CleanDiskView: View {
    @EnvironmentObject var vm: AppViewModel
    @State private var section = CleanSection.caches

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Clean").font(.title2.bold())
                Text(vm.diskInfo.map { "\($0.freeStr) available on this Mac" } ?? "Free up space on this Mac")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                Picker("Section", selection: $section) {
                    ForEach(CleanSection.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("Section", selection: $section) {
                    ForEach(CleanSection.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            .disabled(vm.isCleaning || vm.isScanning)
            switch section {
            case .caches: caches
            case .files: LargeFilesView()
            case .apps: UninstallView()
            case .worktrees, .models, .system:
                CleanSpecializedView(section: section).id(section)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $vm.showResults) {
            CleanResultsView().environmentObject(vm)
        }
    }

    private var caches: some View {
        PagePanel(title: "Caches and project files", detail: CleanSection.caches.explanation, fills: !vm.artifacts.isEmpty) {
            if vm.artifacts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button(vm.isScanning ? "Scanning…" : "Scan") { Task { await vm.scan() } }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(vm.isScanning || vm.isCleaning)
                    Text("Checks your home folder, including rebuildable project folders, and system caches. Nothing is removed during a scan.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    SearchBox(prompt: "Search results", text: $vm.searchText)
                    Picker("Category", selection: $vm.selectedCategory) {
                        Text("All categories").tag(Optional<ArtifactCategory>.none)
                        ForEach(ArtifactCategory.allCases) { Text($0.displayName).tag(Optional($0)) }
                    }
                    .labelsHidden().fixedSize()
                    Button(vm.isScanning ? "Scanning…" : "Scan again") { Task { await vm.scan() } }
                        .disabled(vm.isScanning || vm.isCleaning)
                }
                ArtifactTableView()
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button("Select safe picks") { vm.selectAll() }.disabled(vm.isCleaning || vm.isScanning)
                        Button("Clear selection") { vm.deselectAll() }.disabled(vm.isCleaning)
                        Spacer()
                        Text("\(formatBytes(vm.selectedSize)) selected").bold()
                        Button("Review cleanup") { vm.requestClean() }
                            .buttonStyle(.borderedProminent).disabled(!vm.canClean)
                    }
                    Text("Safe picks leave out unknown, system and review items.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Text(vm.statusMessage).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

struct SearchBox: View {
    let prompt: String
    @Binding var text: String
    var icon = "magnifyingglass"

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.tertiary)
            TextField(prompt, text: $text).textFieldStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct ItemRow<Leading: View, Trailing: View>: View {
    let title: String
    let detail: String
    let note: String
    let noteIcon: String
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            leading
            VStack(alignment: .leading, spacing: 3) {
                Text(title).bold().lineLimit(1)
                Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(detail)
                Label(note, systemImage: noteIcon).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }
}

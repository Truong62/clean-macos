import AppKit
import SwiftUI

struct CleanDiskView: View {
    @EnvironmentObject var vm: AppViewModel
    @State private var section = CleanSection.caches

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("Clean").font(.system(size: 24, weight: .bold))
                Spacer()
                if let info = vm.diskInfo {
                    Text("\(info.freeStr) available").font(.system(size: 14, weight: .bold))
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) {
                    ForEach(CleanSection.allCases) { item in
                        Button(item.rawValue) { section = item }
                            .buttonStyle(.plain)
                            .font(.system(size: 14, weight: section == item ? .bold : .regular))
                            .foregroundStyle(section == item ? Color.accentColor : Color.primary)
                    }
                }
                Picker("Storage", selection: $section) {
                    ForEach(CleanSection.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            .disabled(vm.isCleaning || vm.isScanning)
            Text(section.explanation).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            switch section {
            case .caches: caches
            case .files: LargeFilesView()
            case .apps: UninstallView()
            case .worktrees, .models, .system:
                CleanSpecializedView(section: section).id(section)
            }
        }
        .padding(20)
        .font(.system(size: 14))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $vm.showResults) {
            CleanResultsView().environmentObject(vm)
        }
    }

    private var caches: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Project folder", text: $vm.scanPath).textFieldStyle(.plain)
                Button("Choose folder") { chooseFolder() }
                Button(vm.isScanning ? "Scanning…" : "Scan") { Task { await vm.scan() } }
                    .disabled(vm.isScanning || vm.isCleaning)
            }
            Text("Include your project folder to find rebuildable dependencies and build output.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            if vm.artifacts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(vm.isScanning ? "Checking your files…" : "Review storage before cleaning")
                        .font(.system(size: 18, weight: .bold))
                    Text("Scan results explain what can be rebuilt and what needs your review. Nothing is removed during a scan.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                HStack {
                    TextField("Search results", text: $vm.searchText).textFieldStyle(.plain)
                    Picker("Category", selection: $vm.selectedCategory) {
                        Text("All categories").tag(Optional<ArtifactCategory>.none)
                        ForEach(ArtifactCategory.allCases) { Text($0.displayName).tag(Optional($0)) }
                    }
                    .frame(maxWidth: 220)
                }
                Text("Select safe picks excludes unknown, system and review items.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                ArtifactTableView()
            }
            HStack {
                Button("Select safe picks") { vm.selectAll() }.disabled(vm.isCleaning || vm.isScanning)
                Button("Clear selection") { vm.deselectAll() }.disabled(vm.isCleaning)
                Spacer()
                Text("\(formatBytes(vm.selectedSize)) selected")
                Button("Review cleanup") { vm.requestClean() }.disabled(!vm.canClean)
            }
            Text(vm.statusMessage).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { vm.scanPath = url.path }
    }
}

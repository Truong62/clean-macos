import AppKit
import SwiftUI

struct ArtifactTableView: View {
    @EnvironmentObject var vm: AppViewModel
    @State private var sortOrder = [KeyPathComparator(\Artifact.size, order: .reverse)]
    @State private var highlighted = Set<Artifact.ID>()

    private var sortedArtifacts: [Artifact] {
        vm.filteredArtifacts.sorted(using: sortOrder)
    }

    var body: some View {
        Table(sortedArtifacts, children: \.children, selection: $highlighted, sortOrder: $sortOrder) {
            TableColumn("") { artifact in
                Toggle("Select \(artifact.name)", isOn: Binding(
                    get: { vm.selectedArtifacts.contains(artifact.id) },
                    set: { isOn in
                        if isOn { vm.selectedArtifacts.insert(artifact.id) } else { vm.selectedArtifacts.remove(artifact.id) }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
            }
            .width(28)

            TableColumn("Name", value: \.name) { artifact in
                nameCell(artifact)
            }
            .width(min: 220, ideal: 260)

            TableColumn("Category", value: \.category.displayName) { artifact in
                Text(artifact.category.displayName).foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 110, max: 140)

            TableColumn("Size", value: \.size) { artifact in
                Text(artifact.sizeHuman).bold()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 90, max: 120)
        }
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: Artifact.ID.self) { ids in
            let items = AppViewModel.flattened(vm.artifacts).filter { ids.contains($0.id) }
            if !items.isEmpty { menu(items) }
        } primaryAction: { ids in
            AppViewModel.flattened(vm.artifacts).filter { ids.contains($0.id) }.forEach(vm.toggleSelection)
        }
    }

    @ViewBuilder private func menu(_ items: [Artifact]) -> some View {
        let allSelected = items.allSatisfy { vm.selectedArtifacts.contains($0.id) }
        Button(allSelected ? "Deselect" : "Select") {
            for item in items {
                if allSelected { vm.selectedArtifacts.remove(item.id) } else { vm.selectedArtifacts.insert(item.id) }
            }
        }
        Divider()
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting(items.flatMap(\.targets).map { URL(fileURLWithPath: $0.path) })
        }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(items.flatMap(\.targets).map(\.path).joined(separator: "\n"), forType: .string)
        }
    }

    private func nameCell(_ artifact: Artifact) -> some View {
        HStack(spacing: 10) {
            Image(systemName: artifact.category.icon)
                .foregroundStyle(artifact.category.color)
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(artifact.name).bold().lineLimit(1)
                    if artifact.needsSudo { tag("Admin", "lock.fill", help: "macOS asks for your administrator password to remove this") }
                    if artifact.isPersonalData { tag("Personal", "person.fill", help: "Your own data, never selected automatically") }
                    if artifact.reclaim.isCommand {
                        Image(systemName: "terminal")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .help("Reclaimed with \(artifact.reclaim.commandString ?? "a command")")
                    }
                    if let warning = artifact.warning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                            .help(warning)
                    }
                }
                Text(artifact.isGroup ? artifact.description : (artifact.path as NSString).abbreviatingWithTildeInPath)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(artifact.isGroup ? artifact.description : "\(artifact.description)\n\(artifact.path)")
    }

    private func tag(_ text: String, _ icon: String, help: String) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline.bold())
            .foregroundStyle(.secondary)
            .fixedSize()
            .help(help)
    }
}

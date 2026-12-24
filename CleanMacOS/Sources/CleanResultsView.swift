import SwiftUI
import AppKit

struct CleanResultsView: View {
    @EnvironmentObject var vm: AppViewModel
    private var result: CleanResult? { vm.lastCleanResult }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Cleanup results").font(.system(size: 24, weight: .bold))
            HStack(spacing: 24) {
                metric("Moved to Trash", value: formatBytes(result?.totalMovedToTrash ?? 0))
                metric("Observed space gain", value: result?.realFreedStr ?? "0 B")
                metric("Completed", value: "\(result?.okCount ?? 0)")
                metric("Kept or failed", value: "\(result?.detailedFailureCount ?? 0)")
            }
            Text("Trash still uses disk space. Observed space changes may also include other apps and APFS activity. MacKit never empties Trash.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(result?.deleted ?? []) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(item.success ? "Completed" : "Kept or failed"): \(item.name)").fontWeight(.bold)
                            Text(item.path).font(.system(size: 12)).textSelection(.enabled)
                            Text(item.error ?? (item.movedToTrashBytes > 0 ? "Moved to Trash: \(formatBytes(item.movedToTrashBytes))" : "The action completed."))
                                .font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                            ForEach(item.failures) { failure in
                                Text("\(failure.path): \(failure.error ?? "Not removed")")
                                    .font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Copy report") {
                    guard let report = result?.plainTextReport else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                }
                Spacer()
                Button("Done") { vm.showResults = false }
                Button("Scan again") {
                    vm.showResults = false
                    Task { await vm.scan() }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(vm.isScanning || vm.isCleaning)
            }
            Text("Items that failed remain listed with their reason. Scan again after resolving the issue.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .font(.system(size: 14))
        .padding(24)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 480, idealHeight: 600)
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.system(size: 18, weight: .bold))
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

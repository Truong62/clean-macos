import Foundation
import Testing

@testable import CleanMacOS

struct CLIRequestTests {
    func item(_ path: String) -> CleanItem {
        .init(
            artifact: .init(
                path: path, name: "dist", size: 2_000_000_000, category: .developer, description: "Output",
                needsSudo: false), verdict: .init(tier: .safe, reason: "Rebuilt"))
    }

    @Test func arguments() throws {
        #expect(CLIRequest.size("800K") == 800000)
        #expect(CLIRequest.size("1.5GB") == 1_500_000_000)
        #expect(CLIRequest.size("500MB") == 500_000_000)
        #expect(CLIRequest.wrong("sacn", ["scan", "status"]).localizedDescription.contains("scan"))
        for args in [
            ["scan", "--min", "-5"], ["scan", "--all", "--limit", "1"], ["clean", "--review"],
            ["clean", "--except", "x"], ["clean", "--safe", "x"], ["show"], ["scan", "--tier", "other"],
        ] {
            #expect(throws: CLIProblem.self) { try CLIRequest(args) }
        }
        #expect(
            try CLIRequest(["clean", "--safe", "--except", "foo", "--except", "bar"]).flags["except"] == [
                "foo", "bar",
            ])
    }

    @Test func lookup() throws {
        let report = ScanReport(items: [item("/a/dist"), item("/b/dist")], diskFree: nil)
        let id = report.items[0].id
        #expect(id == ScanReport.Item.key("/a/dist"))
        #expect(id.count == 5 && id.first!.isLetter && Set(id).isDisjoint(with: "01oli"))
        #expect(try report.resolve("DIST in A").id == id)
        #expect(throws: CLIProblem.self) { try report.resolve("dist") }
        let collision = ScanReport(items: [item("/36212"), item("/12370")], diskFree: nil)
        #expect(collision.items[0].id == collision.items[1].id)
        #expect(throws: CLIProblem.self) { try collision.resolve(collision.items[0].id) }
    }

    @Test func columns() {
        #expect(CLITerminal.length("Việt中👩‍💻") == 8)
        #expect(CLITerminal.length(CLITerminal.cut("Đà Nẵng🧑‍🚀", 6)) <= 6)
        #expect(!CLITerminal.safe("\u{1b}[2J\n").contains("\u{1b}"))
        for width in [60, 80, 110] {
            let t = CLITerminal(width: width, height: 24, color: false)
            let report = ScanReport(
                items: [item("/" + String(repeating: "中", count: 80) + "/dist")], diskFree: nil)
            #expect(
                t.scan(report).components(separatedBy: "\n").allSatisfy { CLITerminal.length($0) <= width })
        }
    }

    @Test func stricter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("credentials.json"))
        let result = CleanInventory.checked(
            [item(root.path)], open: [],
            context: .init(
                home: root.path, userTemp: "", userCache: "", runningApps: [], now: .now,
                project: { _ in nil }))
        #expect(result.0.isEmpty)
        #expect(result.1.first?.error == "Contains sign-in data")
    }

    @Test func filtersAndManualID() throws {
        let manual = CleanItem(
            artifact: item("/private/dist").artifact,
            verdict: .init(tier: .manual, reason: "Personal data"))
        let items = [item("/a/dist"), item("/b/dist"), manual]
        let report = ScanReport(items: items, diskFree: nil)
        let request = try CLIRequest([
            "scan", "--type", "developer", "--min", "1.5GB", "--find", "/B", "--tier", "safe",
        ])
        #expect(try report.filtered(request).map(\.path) == ["/b/dist"])
        let excluded = try CLIRequest([
            "clean", "--safe", "--except", report.items[0].id, "--except", "dist in B",
        ])
        #expect(try report.filtered(excluded).map(\.path) == [manual.artifact.path])
        let path = try report.resolve(report.items[2].id).path
        #expect(throws: CleanCLIError.manualOnly([path])) {
            try CleanAgent.choose(.paths([path]), from: items)
        }
        #expect(
            try CleanCommand.parse(["stop", "--port", "3000"])
                == .request(CLIRequest(["stop", "--port", "3000"])))
    }

    @Test func previewNamesAndCache() throws {
        let scan = ScanReport(items: [item("/a/dist")], diskFree: nil)
        let copy = try JSONDecoder().decode(ScanReport.self, from: JSONEncoder().encode(scan))
        #expect(try copy.resolve(scan.items[0].id).name == "dist in a")
        #expect(CLITerminal.count(1) == "1 item")
        let terminal = CLITerminal(width: 60, height: 15, color: false)
        let path = String(repeating: "東京👩‍💻", count: 25)
        #expect(terminal.wrap(path).joined() == path)
        #expect(terminal.wrap(path).allSatisfy { CLITerminal.length($0) <= 60 })
    }
}

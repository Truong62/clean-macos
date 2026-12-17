import Testing

@testable import CleanMacOS

struct CLIPickerTests {
    @Test func navigation() {
        var p = CLIPicker(
            "Pick",
            [
                .init(name: "z", tier: .safe, type: "developer"), .init(name: "b", tier: .safe),
                .init(name: "a"), .init(name: "manual", tier: .manual),
            ])
        func press(_ k: String) -> CLIPicker.Event { p.key(k, page: 2) }
        #expect(p.picked == [0, 1])
        _ = press("end")
        _ = press(" ")
        #expect(!p.picked.contains(3))
        _ = press("k")
        _ = press(" ")
        _ = press("a")
        #expect(p.picked == [2])
        _ = press("a")
        #expect(p.picked == [0, 1, 2])
        _ = press("home")
        _ = press("pgdn")
        #expect(press("right") == .show(2))
        p.details = ["details"]
        _ = press("left")
        #expect(p.details.isEmpty)
        _ = press("pgup")
        _ = press("down")
        _ = press("up")
        _ = press("j")
        #expect(press("o") == .open(1))
        _ = press("s")
        #expect(p.visible.first == 1)
        _ = press("t")
        #expect(p.visible == [0])
        _ = press("t")
        _ = press("/")
        _ = press("b")
        #expect(p.visible == [1])
        _ = press("delete")
        _ = press("esc")
        #expect(press("enter") == .stay)
        #expect(press("enter") == .stay)
        #expect(!p.confirming)
        _ = press("enter")
        _ = press("down")
        #expect(press("enter") == .finish)
        #expect(press("y") == .finish)
        #expect(press("q") == .quit)
        #expect(press("interrupt") == .quit)
        _ = press("esc")
        #expect(press("esc") == .quit)
    }

    @Test func scroll() {
        var p = CLIPicker("Pick", (0..<100).map { .init(name: "file \($0)") })
        _ = p.key("end", page: 10)
        for width in [60, 80, 110] {
            let lines = p.render(.init(width: width, height: 15, color: false))
            #expect(lines.count <= 15)
            #expect(lines.contains { $0.hasPrefix(">") && $0.contains("99") })
            #expect(lines.allSatisfy { CLITerminal.length($0) <= width })
        }
    }

    @Test func detailSelectionAndConfirmation() {
        var picker = CLIPicker("Pick", [.init(name: "Review", bytes: 1234)])
        picker.details = ["Review"]
        for width in [57, 77, 107] {
            let term = CLITerminal(width: width, height: 15, color: false)
            #expect(picker.render(term).contains("Not picked"))
            _ = picker.key(" ", page: 5)
            #expect(picker.render(term).contains("Picked"))
            _ = picker.key(" ", page: 5)
        }
        _ = picker.key("left", page: 5)
        _ = picker.key(" ", page: 5)
        _ = picker.key("enter", page: 5)
        let screen = picker.render(.init(width: 57, height: 15, color: false)).joined(separator: "\n")
        #expect(screen.contains("To the Trash"))
        #expect(screen.contains("> Go back"))
        #expect(!screen.contains("Gone for good"))
    }
    @Test func screenSpecificHints() {
        let picker = CLIPicker("Stop", [.init(name: "Task", path: "/tmp")], action: "Stop")
        let screen = picker.render(.init(width: 77, height: 24, color: false)).joined(separator: "\n")
        for key in ["Finder", "all safe", "t type"] { #expect(!screen.contains(key)) }
    }
    @Test func terminalReports() throws {
        let term = CLITerminal(width: 77, height: 24, color: false)
        #expect(term.bar(0.03125, 4) == "▏   ")
        #expect(term.bar(0.125, 4) == "▌   ")
        let report = CleanReport(
            date: .now, isDryRun: false, deleted: [], movedToTrash: [.init(path: "/tmp/a", size: "1 KB", error: nil, name: "Example", bytes: 1024)],
            failed: [], freed: "0 B", diskFree: "20 GB")
        let result = term.results(report, before: "20 GB")
        for width in [60, 80, 110] {
            let t = CLITerminal(width: width - 3, height: 24, color: false)
            let lines = t.results(report, before: "20 GB").components(separatedBy: "\n")
            #expect(lines.allSatisfy { CLITerminal.length($0) <= t.width })
        }
        #expect(result.contains("1 item is in the Trash"))
        #expect(result.contains("20 GB free before"))
        #expect(try CLIRequest(["clean", "--safe", "--except", "My folder"]).confirmation == "mackit clean --safe --except 'My folder' --yes")
    }
}

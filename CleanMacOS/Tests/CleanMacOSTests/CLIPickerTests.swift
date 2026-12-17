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
}

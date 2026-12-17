import Foundation
import Testing

@testable import CleanMacOS

struct CLIToolsTests {
  @Test func ageAndOptions() throws {
    let now = Date()
    for age in ["30d", "6m", "1y"] { #expect(try #require(CLIRequest.age(age, now: now)) < now) }
    for input in [
      "big --older 7h", "stop --port 0", "stop 123 --port 999", "apps --sort cpu", "startup off",
      "startup --yes", "uninstall Something --yes",
    ] {
      #expect(throws: CLIProblem.self) { try CLIRequest(input.components(separatedBy: " ")) }
    }
    #expect(try CLIRequest(["stop", "12", "13", "--yes"]).args == ["12", "13"])
    #expect(try CLIRequest(["processes", "--sort", "memory", "--all"])["sort"] == "memory")
  }

  @Test func portProtection() throws {
    let context = ProcessContext(user: "me", ownTree: [4], networkPorts: [:], problem: { _ in nil })
    func process(_ pid: pid_t, _ user: String, _ path: String, parent: pid_t = 1) -> AuditedProcess
    {
      .init(
        pid: pid, ppid: parent, user: user, cpuPercent: 0, cpuTime: 0, age: 10, memoryBytes: 10,
        command: path, executable: path)
    }
    let samples = [
      process(2, "me", "/System/daemon"), process(3, "other", "/tmp/prog"),
      process(4, "me", "/tmp/own"), process(5, "me", "/tmp/dev"),
    ]
    for pid: pid_t in [2, 3, 4] {
      #expect(throws: CleanCLIError.self) {
        try ProcessAudit.targets([pid], samples: samples, context: context, byPort: true)
      }
    }
    #expect(throws: CleanCLIError.self) {
      try ProcessAudit.targets([5], samples: samples, context: context, byPort: false)
    }
    #expect(try ProcessAudit.targets([5], samples: samples, context: context, byPort: true) == [5])
    #expect(throws: CleanCLIError.self) {
      try ProcessAudit.targets(
        [5], samples: samples + [process(6, "other", "/tmp/prog", parent: 5)], context: context,
        byPort: true)
    }
  }

  @Test func uninstallRefusals() {
    for id in ["com.apple.Mail", "click.ngoctruong.CleanMacOS", "running", "../bad"] {
      let app = InstalledApp(name: "App", bundleID: id, path: "/Applications/App.app")
      #expect(throws: CLIProblem.self) { try UninstallerService.check(app, running: ["running"]) }
    }
  }

  @Test func trashRefusals() {
    for path in ["/Applications/App.app", "/private/tmp/shared"] {
      let row = CLIPicker.Row(name: "file", path: path)
      #expect(throws: CLIProblem.self) {
        try CleanCLI.trashTargets(
          [row], app: nil, open: [], inspect: { _ in ItemFacts(hasSignInData: true) })
      }
      #expect(throws: CLIProblem.self) {
        try CleanCLI.trashTargets(
          [row], app: nil, open: [CleanPolicy.normalized(path)], inspect: { _ in ItemFacts() })
      }
    }
  }
}

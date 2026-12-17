import Foundation
import Testing
@testable import CleanMacOS

struct ProcessAuditTests {
    private let day: TimeInterval = 86_400

    private func process(_ pid: pid_t, parent: pid_t = 1, user: String = "me", cpu: Double = 0, cpuTime: TimeInterval = 0,
                         age: TimeInterval = 60, memory: Int64 = 1_000, path: String = "/Users/me/.nvm/bin/node",
                         command: String = "node watch.js") -> AuditedProcess {
        AuditedProcess(pid: pid, ppid: parent, user: user, cpuPercent: cpu, cpuTime: cpuTime, age: age, memoryBytes: memory,
                       command: command, executable: path)
    }

    private func items(_ processes: [AuditedProcess], own: Set<pid_t> = [], ports: [pid_t: [Int]] = [:],
                       problem: String? = nil) -> [ProcessReport.Item] {
        ProcessAudit.items(from: processes, in: ProcessContext(user: "me", ownTree: own, networkPorts: ports) { _ in problem })
    }

    @Test func readsProcessLines() throws {
        let line = "96970 96959 me 99.1 558224 09-19:23:16 12287:30.37 node /a b/babel.js --watch"
        let process = try #require(AuditedProcess.parse(line[...]))
        #expect(process.pid == 96970 && process.ppid == 96959 && process.memoryBytes == 558_224 * 1_024)
        #expect(process.age == 9 * day + 19 * 3_600 + 23 * 60 + 16)
        #expect(process.cpuTime == 12287 * 60 + 30.37)
        #expect(process.command == "node /a b/babel.js --watch")
        #expect(AuditedProcess.parse("broken line") == nil)
    }

    @Test func flagsOnlySustainedCPUAndLargeMemory() {
        #expect(items([process(2, cpu: 99, cpuTime: 1_800)]).count == 1)
        #expect(items([process(2, cpu: 99, cpuTime: 1_799)]).isEmpty)
        #expect(items([process(2, cpu: 49, cpuTime: 90_000)]).isEmpty)
        #expect(items([process(2, memory: 1_073_741_824)]).count == 1)
        #expect(items([process(2, memory: 1_073_741_823)]).isEmpty)
    }

    @Test func reportsOnlyTheTopOfAnOldProcessTree() {
        let old = [process(2, age: day), process(3, parent: 2, age: day), process(4, age: day - 1)]
        #expect(items(old).map(\.pid) == [2])
        for path in ["/Applications/Slack.app/Contents/MacOS/Slack", "/usr/libexec/rapportd", "/bin/zsh", ""] {
            #expect(items([process(2, age: 9 * day, path: path)]).isEmpty)
        }
    }

    @Test func flagsTunnelsOpenPortsAndProblems() {
        #expect(items([process(2, path: "/opt/homebrew/bin/cloudflared")]).first?.concerns.count == 1)
        #expect(items([process(2)], ports: [2: [8000]]).first?.concerns == ["Other devices on the network can reach port 8000"])
        #expect(items([process(2)], problem: "Not signed").first?.concerns == ["Suspicious: Not signed"])
    }

    @Test func protectsOtherUsersAndTheCallingTree() {
        let heavy = { (pid: pid_t, user: String) in self.process(pid, user: user, cpu: 99, cpuTime: 9_000) }
        let found = items([heavy(2, "me"), heavy(3, "root"), heavy(4, "me")], own: [4])
        #expect(Dictionary(uniqueKeysWithValues: found.map { ($0.pid, $0.canStop) }) == [2: true, 3: false, 4: false])
    }

    @Test func walksUpAndDownTheTree() {
        let all = [process(2), process(3, parent: 2), process(4, parent: 3), process(5)]
        #expect(ProcessAudit.tree(of: [2], in: all) == [2, 3, 4])
        #expect(ProcessAudit.ownTree(of: 4, in: all) == [4, 3, 2])
        let terminal = process(10, path: "/Applications/Orca.app/Contents/MacOS/Orca")
        let session = [terminal, process(11, parent: 10), process(12, parent: 11, path: "/bin/zsh"), process(13, parent: 11), process(14, parent: 10)]
        #expect(ProcessAudit.ownTree(of: 12, in: session) == [10, 11, 12, 13])
        #expect(ProcessAudit.parseFolders("p2\nfcwd\nn/Users/me/app\np3\nfcwd\nn/\n") == [2: "/Users/me/app"])
    }

    @Test func hidesSecretsInCommands() {
        #expect(ProcessAudit.redacted("tool --api-key abc --token=xyz run") == "tool --api-key *** --token=*** run")
        #expect(ProcessAudit.redacted("psql postgres://me:pw@host/db") == "psql postgres://***@host/db")
        #expect(ProcessAudit.redacted("node server.js --port 3000") == "node server.js --port 3000")
    }

    @Test func parsesTheStopCommand() throws {
        #expect(try CleanCommand.parse(["processes"]) == .processes)
        #expect(try CleanCommand.parse(["stop", "--pid", "12", "--yes"]) == .stop([12], isConfirmed: true))
        for broken in [["stop"], ["stop", "--yes"], ["stop", "--pid"], ["stop", "--pid", "1"], ["stop", "--pid", "node"], ["processes", "--yes"]] {
            #expect(throws: CleanCLIError.usage) { try CleanCommand.parse(broken) }
        }
    }
}

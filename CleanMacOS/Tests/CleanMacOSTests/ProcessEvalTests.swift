import Foundation
import Testing
@testable import CleanMacOS

struct ProcessCase: Decodable, CustomTestStringConvertible {
    struct Entry: Decodable {
        let pid, ppid: pid_t
        let user, path, command: String
        let cpuPercent: Double
        let cpuSeconds, ageSeconds: TimeInterval
        let memoryBytes: Int64
        let networkPorts: [Int]
        let problem: String?
    }

    let id, user, why: String
    let processes: [Entry]
    let agentPid: pid_t
    let expectedListed, expectedStoppable: [pid_t]

    var testDescription: String { id }
}

struct RedactionCase: Decodable, CustomTestStringConvertible {
    let id, command, expected, why: String

    var testDescription: String { id }
}

struct ProcessEvalTests {
    @Test(arguments: try EvalFile.load([ProcessCase].self, "process-cases.json"))
    func listsAndProtectsProcesses(_ example: ProcessCase) {
        let samples = example.processes.map {
            AuditedProcess(pid: $0.pid, ppid: $0.ppid, user: $0.user, cpuPercent: $0.cpuPercent, cpuTime: $0.cpuSeconds, age: $0.ageSeconds,
                           memoryBytes: $0.memoryBytes, command: $0.command, executable: $0.path)
        }
        let ports = Dictionary(uniqueKeysWithValues: example.processes.filter { !$0.networkPorts.isEmpty }.map { ($0.pid, $0.networkPorts) })
        let problems = Dictionary(example.processes.compactMap { entry in entry.problem.map { (entry.path, $0) } },
                                  uniquingKeysWith: { first, _ in first })
        let context = ProcessContext(user: example.user, ownTree: ProcessAudit.ownTree(of: example.agentPid, in: samples),
                                     networkPorts: ports) { problems[$0] }
        let items = ProcessAudit.items(from: samples, in: context)
        #expect(items.map(\.pid).sorted() == example.expectedListed.sorted(), "\(example.why)")
        #expect(items.filter(\.canStop).map(\.pid).sorted() == example.expectedStoppable.sorted(), "\(example.why)")
    }

    @Test(arguments: try EvalFile.load([RedactionCase].self, "redaction-cases.json"))
    func hidesSecrets(_ example: RedactionCase) {
        #expect(ProcessAudit.redacted(example.command) == example.expected, "\(example.why)")
    }
}

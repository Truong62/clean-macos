import Darwin
import Foundation

struct AuditedProcess: Equatable {
    let pid, ppid: pid_t
    let user: String
    let cpuPercent: Double
    let cpuTime, age: TimeInterval
    var memoryBytes: Int64
    let command: String
    var executable = ""

    var name: String { (executable as NSString).lastPathComponent }

    static func parse(_ line: Substring) -> AuditedProcess? {
        let fields = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true).map(String.init)
        guard fields.count == 8, let pid = pid_t(fields[0]), let ppid = pid_t(fields[1]), let cpu = Double(fields[3]),
              let rss = Int64(fields[4]), let age = seconds(fields[5]), let cpuTime = seconds(fields[6]) else { return nil }
        return AuditedProcess(pid: pid, ppid: ppid, user: fields[2], cpuPercent: cpu, cpuTime: cpuTime, age: age,
                             memoryBytes: rss * 1_024, command: fields[7])
    }

    static func seconds(_ text: String) -> TimeInterval? {
        let days = text.split(separator: "-")
        guard let clock = days.last, days.count <= 2 else { return nil }
        let parts = clock.split(separator: ":").map { Double($0) }
        guard !parts.contains(nil) else { return nil }
        let time = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        return time + (days.count == 2 ? (Double(days[0]) ?? 0) * 86_400 : 0)
    }
}

struct ProcessContext {
    let user: String
    let ownTree: Set<pid_t>
    let networkPorts: [pid_t: [Int]]
    let problem: (String) -> String?
}

struct ProcessReport: Encodable {
    struct Memory: Encodable {
        let used, total, pressure, swap: String
    }
    struct Item: Encodable, Equatable {
        let pid: pid_t
        var name: String
        let command, memory, runningFor: String
        let cpuPercent: Double
        let concerns: [String]
        let canStop: Bool
        var folder: String?
        var memoryBytes: Int64 = 0
        var age: TimeInterval = 0
    }

    let memory: Memory
    let items: [Item]
}

struct StopReport: Codable {
    struct Entry: Codable {
        let pid: pid_t
        let name: String
        let error: String?
    }

    let date: Date
    let isDryRun: Bool
    let stopped, failed: [Entry]
}

enum ProcessAudit {
    static let heavyCPUPercent = 50.0
    static let heavyCPUTime: TimeInterval = 30 * 60
    static let heavyMemory: Int64 = 1_073_741_824
    static let leftoverAge: TimeInterval = 86_400
    static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "login", "tmux", "screen", "script", "ssh-agent"]
    static let tunnels: Set<String> = ["cloudflared", "ngrok", "localtunnel", "lt", "bore", "frpc"]
    static let systemFolders = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/bin/"]
    static let managedFolders = ["/System/", "/usr/", "/Library/", "/Applications/", "/sbin/", "/bin/"]

    static func items(from samples: [AuditedProcess], in context: ProcessContext, all: Bool = false) -> [ProcessReport.Item] {
        let leftovers = Set(samples.filter { isLeftover($0, user: context.user) }.map(\.pid))
        return samples.compactMap { sample in
            let concerns = concerns(of: sample, isLeftoverRoot: leftovers.contains(sample.pid) && !leftovers.contains(sample.ppid), in: context)
            guard all || !concerns.isEmpty else { return nil }
            return ProcessReport.Item(
                pid: sample.pid, name: sample.name, command: redacted(sample.command), memory: formatBytes(sample.memoryBytes),
                runningFor: duration(sample.age), cpuPercent: sample.cpuPercent, concerns: concerns,
                canStop: sample.user == context.user && sample.pid > 1 && !context.ownTree.contains(sample.pid)
                    && !sample.executable.isEmpty && !systemFolders.contains(where: sample.executable.hasPrefix), memoryBytes: sample.memoryBytes, age: sample.age)
        }.sorted { ($0.cpuPercent, $0.concerns.count) > ($1.cpuPercent, $1.concerns.count) }
    }

    static func redacted(_ command: String) -> String {
        [(#"(?i)([a-z0-9_-]*(?:token|passw(?:or)?d|secret|api[_-]?key)[a-z0-9_-]*[= ])\S+"#, "$1***"),
         (#"://[^/\s@]+@"#, "://***@")].reduce(command) {
            $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression)
        }
    }

    static func tree(of roots: [pid_t], in samples: [AuditedProcess]) -> [pid_t] {
        let children = Dictionary(grouping: samples, by: \.ppid)
        var found = roots, index = 0
        while index < found.count {
            found += (children[found[index]] ?? []).map(\.pid).filter { !found.contains($0) }
            index += 1
        }
        return found
    }

    static func ownTree(of pid: pid_t, in samples: [AuditedProcess]) -> Set<pid_t> {
        let processes = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var ancestors: [AuditedProcess] = [], current = pid
        while current > 1, let process = processes[current], !ancestors.contains(process) {
            ancestors.append(process)
            current = process.ppid
        }
        let agent = ancestors.first { !shells.contains($0.name) }.flatMap { isManaged($0.executable) ? nil : $0.pid }
        return Set(ancestors.map(\.pid) + (agent.map { tree(of: [$0], in: samples) } ?? []))
    }

    static func displayName(_ path: String, folder: String?) -> String {
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent as NSString
        if parent.lastPathComponent == "versions", !name.isEmpty, name.allSatisfy({ $0.isNumber || $0 == "." }) {
            return (parent.deletingLastPathComponent as NSString).lastPathComponent + " " + name
        }
        if ["node", "python", "python3", "ruby", "java", "bun", "deno"].contains(name), let folder {
            let suffix = CLITerminal.shortPath(folder).split(separator: "/").filter { $0 != "~" }.suffix(3).joined(separator: "/")
            if !suffix.isEmpty { return name + " in " + suffix }
        }
        return name.isEmpty ? "Unknown task" : name
    }

    static func report(all: Bool = false) async throws -> ProcessReport {
        let samples = try samples()
        let found = items(from: samples, in: await context(samples), all: all)
        let paths = Dictionary(samples.map { ($0.pid,$0.executable) },uniquingKeysWith:{ a,_ in a })
        let folders = folders(of: found.map(\.pid))
        let items = found.map { item in
            var item = item
            item.folder = folders[item.pid]
            item.name = displayName(paths[item.pid] ?? item.name, folder: item.folder)
            return item
        }
        let usage = ProcessService().memoryUsage()
        let swap = CommandRunner.run("/usr/sbin/sysctl", ["-n", "vm.swapusage"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProcessReport(memory: .init(used: formatBytes(Int64(usage.usedBytes)), total: formatBytes(Int64(usage.totalBytes)),
                                           pressure: "\(usage.pressure)", swap: swap), items: items)
    }

    static func targets(_ pids: [pid_t], samples: [AuditedProcess], context: ProcessContext, byPort: Bool) throws -> [pid_t] {
        let candidates = items(from: samples, in: context, all: true)
        guard !pids.isEmpty else { throw CleanCLIError.usage }
        let targets = tree(of: pids, in: samples)
        for pid in targets {
            guard let item = candidates.first(where: { $0.pid == pid }) else {
                throw CleanCLIError.processRefusal("Task \(pid) is no longer listed.")
            }
            guard item.canStop else {
                let reason: String
                if context.ownTree.contains(pid) { reason = "belongs to this session" }
                else if samples.first(where: { $0.pid == pid })?.user != context.user { reason = "belongs to another user" }
                else { reason = "is protected by macOS or could not be identified" }
                throw CleanCLIError.processRefusal("Task \(pid) \(reason).")
            }
            if !byPort && pids.contains(pid) && item.concerns.isEmpty {
                throw CleanCLIError.processRefusal("Task \(pid) is not on the current list from mackit processes.")
            }
        }
        return targets
    }

    static func stop(_ pids: [pid_t], isConfirmed: Bool, progress: CLIProgress? = nil, port: Int? = nil) async throws -> StopReport {
        let samples = try samples()
        let context = await context(samples)
        var roots = pids
        if let port {
            roots = await PortsService().list().filter { $0.port == port }.map(\.pid)
            guard !roots.isEmpty else { throw CLIProblem("No program is listening on port \(port).") }
        }
        let targets = try targets(roots, samples: samples, context: context, byPort: port != nil)
        let names = Dictionary(samples.map { ($0.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let entry = { (pid: pid_t, error: String?) in StopReport.Entry(pid: pid, name: names[pid] ?? "", error: error) }
        guard isConfirmed else { return StopReport(date: .now, isDryRun: true, stopped: targets.map { entry($0, nil) }, failed: []) }
        let service = ProcessService(), running = await service.list()
        guard !running.isEmpty else { throw CleanCLIError.processList }
        progress?.begin("Stopping processes", total: targets.count)
        var stopped: [StopReport.Entry] = [], failed: [StopReport.Entry] = []
        for pid in targets {
            defer { progress?.advance() }
            do {
                if !ProcessService.processIsGone(pid) {
                    guard let process = running.first(where: { $0.pid == pid }) else {
                        throw ProcessServiceError.didNotExit(names[pid] ?? "", pid)
                    }
                    _ = try await service.terminate(process, mode: .graceful)
                }
                stopped.append(entry(pid, nil))
            } catch {
                if ProcessService.processIsGone(pid) {
                    stopped.append(entry(pid, nil))
                } else {
                    failed.append(entry(pid, error.localizedDescription))
                }
            }
        }
        return StopReport(date: .now, isDryRun: false, stopped: stopped, failed: failed)
    }

    private static func concerns(of sample: AuditedProcess, isLeftoverRoot: Bool, in context: ProcessContext) -> [String] {
        let isManaged = isManaged(sample.executable)
        let isOwn = sample.user == context.user
        var found: [String] = []
        if sample.cpuPercent >= heavyCPUPercent, sample.cpuTime >= heavyCPUTime {
            found.append("Heavy CPU for a long time: \(Int(sample.cpuPercent))% now, \(duration(sample.cpuTime)) of CPU time in total")
        }
        if sample.memoryBytes >= heavyMemory { found.append("Uses \(formatBytes(sample.memoryBytes)) of memory") }
        if isOwn, tunnels.contains(sample.name) { found.append("May share a local port with the internet") }
        if isOwn, !isManaged, let ports = context.networkPorts[sample.pid] {
            found.append("Other devices on the network can reach port \(ports.map(String.init).joined(separator: ", "))")
        }
        if isOwn, !isManaged, let problem = context.problem(sample.executable) { found.append("Suspicious: \(problem)") }
        if isLeftoverRoot { found.append("Background process outside any app, running for \(duration(sample.age))") }
        return found
    }

    private static func isLeftover(_ sample: AuditedProcess, user: String) -> Bool {
        sample.user == user && sample.age >= leftoverAge && !isManaged(sample.executable) && !shells.contains(sample.name)
    }

    private static func isManaged(_ executable: String) -> Bool {
        executable.isEmpty || executable.contains(".app/Contents/") && !executable.contains("/Python.app/")
            || managedFolders.contains { executable.hasPrefix($0) && !executable.hasPrefix("/usr/local/") }
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3_600
        return hours >= 48 ? "\(hours / 24) days" : hours >= 1 ? "\(hours) h" : "\(Int(seconds) / 60) min"
    }

    static func parseFolders(_ output: String) -> [pid_t: String] {
        var folders: [pid_t: String] = [:], pid: pid_t = 0
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p") { pid = pid_t(line.dropFirst()) ?? 0 }
            if line.hasPrefix("n"), line != "n/" { folders[pid] = String(line.dropFirst()) }
        }
        return folders
    }

    static func folders(of pids: [pid_t]) -> [pid_t: String] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.map(String.init).joined(separator: ",")
        return parseFolders(CommandRunner.run("/usr/sbin/lsof", ["-w", "-a", "-p", list, "-d", "cwd", "-Fpn"]).output)
    }

    static func samples() throws -> [AuditedProcess] {
        let result = CommandRunner.run("/bin/ps", ["-Aww", "-o", "pid=,ppid=,user=,%cpu=,rss=,etime=,time=,args="])
        return try parseSamples(result).map { sample in
            var sample = sample
            sample.executable = SecurityScan.executablePath(sample.pid) ?? ""
            sample.memoryBytes = footprint(sample.pid) ?? sample.memoryBytes
            return sample
        }
    }

    static func parseSamples(_ result: CommandResult) throws -> [AuditedProcess] {
        let samples = result.output.split(separator: "\n").compactMap(AuditedProcess.parse).filter { $0.pid != getpid() }
        guard result.status == 0, !samples.isEmpty else { throw CleanCLIError.processList }
        return samples
    }

    private static func context(_ samples: [AuditedProcess]) async -> ProcessContext {
        let ports = await PortsService().list().filter { !$0.isLocalOnly }
        let own = samples.filter { $0.user == NSUserName() && !isManaged($0.executable) }
        let problems = Set(own.map(\.executable)).reduce(into: [String: String]()) { $0[$1] = problem(at: $1) }
        return ProcessContext(user: NSUserName(), ownTree: ownTree(of: getppid(), in: samples),
                              networkPorts: Dictionary(grouping: ports, by: \.pid).mapValues { $0.map(\.port).sorted() }) { problems[$0] }
    }

    private static func problem(at path: String) -> String? {
        if SecurityScan.usesSharedFolder(path) { return SecurityProblem.sharedFolder.rawValue }
        if (path as NSString).lastPathComponent.hasPrefix(".") { return SecurityProblem.hiddenFile.rawValue }
        return SecurityScan.signatureProblem(path).flatMap { $0 == .unidentified ? nil : $0.rawValue }
    }

    private static func footprint(_ pid: pid_t) -> Int64? {
        var usage = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return status == 0 ? Int64(usage.ri_phys_footprint) : nil
    }
}

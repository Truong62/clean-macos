import Foundation

final class CLIProgress: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mackit.progress")
    private let started = DispatchTime.now()
    private let terminal: Bool
    private let dumb: Bool
    private var timer: DispatchSourceTimer?
    private var step = ""
    private var bytes: Int64 = 0
    func found(_ size: Int64) { if terminal { queue.sync { bytes += size } } }
    private var count = 0
    private var total = 0

    init(terminal: Bool = isatty(STDERR_FILENO) == 1, dumb: Bool = ProcessInfo.processInfo.environment["TERM"] == "dumb") {
        self.terminal = terminal
        self.dumb = dumb
    }

    static func line(_ step: String, count: Int, total: Int, ticks: Int, terminal: Bool, dumb: Bool) -> String {
        guard terminal else { return "" }
        if dumb { return step + "\n" }
        let frames = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
        let detail = total > 0 ? ", \(count) of \(total)" : ""
        let elapsed = " (\(ticks / 10) s)"
        let available = CLITerminal.current.width - 2 - elapsed.count
        let label = CLITerminal.length(step + detail) <= available ? step + detail : CLITerminal.cut(step, available)
        return "\r\u{1B}[2K  \(frames[ticks % frames.count]) \(label)\(elapsed)"
    }

    func begin(_ name: String, total: Int = 0) {
        guard terminal else { return }
        queue.sync {
            if timer == nil { bytes = 0 }
            step = name
            count = 0
            self.total = total
            render()
            if !dumb && timer == nil {
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
                source.setEventHandler { [weak self] in self?.render() }
                source.resume()
                timer = source
            }
        }
    }

    func advance() {
        if terminal && !dumb { queue.sync { count += 1 } }
    }

    private func render() {
        let ticks = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 100_000_000)
        FileHandle.standardError.write(
            Data(
                Self.line(
                    bytes > 0 ? step + ", " + formatBytes(bytes) + " found" : step, count: count, total: total, ticks: ticks, terminal: terminal,
                    dumb: dumb
                ).utf8))
    }

    func finish() {
        queue.sync {
            guard let timer else { return }
            timer.cancel()
            self.timer = nil
            FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8))
        }
    }
}

enum CLIEnvironment {
    private static let handle = UnsafeMutableRawPointer(bitPattern: -2)

    static var sandboxed: Bool {
        typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
        guard let symbol = dlsym(handle, "sandbox_check") else { return false }
        return unsafeBitCast(symbol, to: Check.self)(getpid(), nil, 0) > 0
    }

    static func retryWithAppPermission() {
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        var attributes: posix_spawnattr_t?
        guard getenv("MACKIT_OWN_PERMISSION") == nil,
            let path = Bundle.main.executablePath,
            let symbol = dlsym(handle, "responsibility_spawnattrs_setdisclaim"),
            posix_spawnattr_init(&attributes) == 0
        else { return }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)) == 0,
            unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1) == 0,
            setenv("MACKIT_OWN_PERMISSION", "1", 1) == 0
        else { return }
        _ = posix_spawn(nil, path, nil, &attributes, CommandLine.unsafeArgv, environ)
    }
}

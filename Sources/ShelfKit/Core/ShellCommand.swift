import Darwin
import Foundation

public struct ShellOutput: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { exitCode == 0 }

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ShellError: LocalizedError {
    case failedToLaunch(String, String)
    case timedOut(String)

    public var errorDescription: String? {
        switch self {
        case .failedToLaunch(let bin, let err): return L10n.t("无法执行 \(bin)：\(err)", "Could not run \(bin): \(err)")
        case .timedOut(let bin): return L10n.t("执行超时：\(bin)", "Timed out: \(bin)")
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func setTrue() {
        lock.lock(); value = true; lock.unlock()
    }

    func get() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

public enum ShellCommand {
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func run(
        _ executable: String,
        args: [String] = [],
        env: [String: String]? = nil,
        cwd: URL? = nil,
        timeout: TimeInterval? = 60
    ) async throws -> ShellOutput {
        let (code, data, err) = try await runRaw(executable, args: args, env: env, cwd: cwd, timeout: timeout)
        return ShellOutput(
            exitCode: code,
            stdout: String(data: data, encoding: .utf8) ?? "",
            stderr: err
        )
    }

    public static func runRaw(
        _ executable: String,
        args: [String] = [],
        env: [String: String]? = nil,
        cwd: URL? = nil,
        timeout: TimeInterval? = 30
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: String) {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = args
                if let cwd { proc.currentDirectoryURL = cwd }
                if let env {
                    var merged = ProcessInfo.processInfo.environment
                    for (k, v) in env { merged[k] = v }
                    proc.environment = merged
                }

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                } catch {
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    cont.resume(throwing: ShellError.failedToLaunch(executable, error.localizedDescription))
                    return
                }

                // Close parent copies of write ends immediately so readers always see EOF cleanly.
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()

                let group = DispatchGroup()
                var outData = Data()
                var errData = Data()

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    outData = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
                    try? outPipe.fileHandleForReading.close()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
                    try? errPipe.fileHandleForReading.close()
                    group.leave()
                }

                let timedOut = LockedFlag()
                var timer: DispatchSourceTimer?
                if let timeout, timeout > 0 {
                    let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                    t.schedule(deadline: .now() + timeout)
                    t.setEventHandler {
                        guard proc.isRunning else { return }
                        timedOut.setTrue()
                        proc.terminate()
                        let pid = proc.processIdentifier
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                            if proc.isRunning && pid > 0 {
                                Darwin.kill(pid, SIGKILL)
                            }
                        }
                    }
                    t.resume()
                    timer = t
                }

                proc.waitUntilExit()
                timer?.cancel()
                group.wait()

                if timedOut.get() {
                    cont.resume(throwing: ShellError.timedOut(executable))
                    return
                }

                cont.resume(returning: (proc.terminationStatus, outData, String(data: errData, encoding: .utf8) ?? ""))
            }
        }
    }

    /// Bounded synchronous execution for `applicationWillTerminate` cleanup so hung tools never freeze app quit.
    public static func runSync(
        _ executable: String,
        args: [String],
        env: [String: String]? = nil,
        timeout: TimeInterval = 2.5
    ) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        if let env { proc.environment = env }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do { try proc.run() } catch { return }
        if done.wait(timeout: .now() + timeout) == .timedOut, proc.isRunning {
            proc.terminate()
            if done.wait(timeout: .now() + 0.5) == .timedOut, proc.isRunning, proc.processIdentifier > 0 {
                Darwin.kill(proc.processIdentifier, SIGKILL)
            }
        }
    }
}

/// Shared atomic JSON persistence for both Android and Windows shelf stores.
public enum JSONShelfStore {
    public static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(type, from: data)
    }

    public static func save<T: Encodable>(_ value: T, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Zero-CPU crash-proof watchdog powered by kernel pipe EOF semantics.
/// While the host app is alive, `/bin/sh` blocks in `read` (0% CPU).
/// - Clean exit (`disarm()`): writes `"CLEAN\n"`, watchdog exits silently.
/// - Crash or `SIGKILL`: macOS kernel closes the write FD immediately without `"CLEAN"`,
///   so the watchdog executes `onCrashScript` to reap child daemons (`wineserver -k9` / `adb emu kill`).
public final class ProcessWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var writeHandle: FileHandle?
    private var proc: Process?

    public init() {}

    public func arm(onCrashScript: String) {
        lock.withLock {
            disarmLocked()
            let pipe = Pipe()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "IFS= read -r line; [ \"$line\" = \"CLEAN\" ] && exit 0; \(onCrashScript)"]
            p.standardInput = pipe.fileHandleForReading
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                try? pipe.fileHandleForReading.close()
                self.writeHandle = pipe.fileHandleForWriting
                self.proc = p
            } catch {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }
    }

    public func disarm() {
        lock.withLock { disarmLocked() }
    }

    private func disarmLocked() {
        if let wh = writeHandle {
            try? wh.write(contentsOf: Data("CLEAN\n".utf8))
            try? wh.close()
            writeHandle = nil
        }
        proc = nil
    }

    deinit { disarm() }
}

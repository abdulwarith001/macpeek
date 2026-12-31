import Darwin
import Foundation

/// Single-session interactive macOS login shell backed by a real PTY (`openpty`).
/// Strictly scoped to the authenticated Mac user and torn down immediately on close or disconnect.
final class TerminalSession: @unchecked Sendable {
    private var masterFD: Int32 = -1
    private var process: Process?
    private var readSource: DispatchSourceRead?
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.macpeek.host.terminal", qos: .userInitiated)
    private let onOutput: @Sendable (Data) -> Void
    private let onClosed: @Sendable (Int32, String) -> Void
    private var didClose = false
    private var windowStart = CFAbsoluteTimeGetCurrent()
    private var bytesInWindow = 0
    private var didEmitThrottleNotice = false
    private static let maxBytesPerWindow = 64 * 1024
    private static let windowDuration: CFAbsoluteTime = 0.1

    init(
        onOutput: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (Int32, String) -> Void
    ) {
        self.onOutput = onOutput
        self.onClosed = onClosed
    }

    deinit {
        stop()
    }

    func start(cols: UInt16, rows: UInt16) throws {
        stop()

        var win = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, &win) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not allocate PTY."
            ])
        }

        let shellPath: String = {
            let candidate = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : "/bin/zsh"
        }()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shellPath)
        proc.arguments = ["-l"]
        proc.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["COLORTERM"] = "truecolor"
        env["PROMPT_EOL_MARK"] = ""
        proc.environment = env

        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        proc.standardInput = slaveHandle
        proc.standardOutput = slaveHandle
        proc.standardError = slaveHandle

        proc.terminationHandler = { [weak self] finished in
            self?.handleTermination(exitCode: finished.terminationStatus, message: "Shell exited.")
        }

        do {
            try proc.run()
        } catch {
            close(master)
            throw error
        }

        lock.lock()
        self.masterFD = master
        self.process = proc
        self.didClose = false
        lock.unlock()

        // Make master FD non-blocking so DispatchSource reads never stall.
        let flags = fcntl(master, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainMaster()
        }
        source.setCancelHandler {
            close(master)
        }
        self.readSource = source
        source.resume()
    }

    func writeInput(_ data: Data) {
        lock.lock()
        let fd = masterFD
        lock.unlock()
        guard fd >= 0, !data.isEmpty else { return }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        lock.lock()
        let fd = masterFD
        lock.unlock()
        guard fd >= 0 else { return }

        var win = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &win)
    }

    func stop() {
        lock.lock()
        let alreadyClosed = didClose
        didClose = true
        let source = readSource
        readSource = nil
        let proc = process
        process = nil
        masterFD = -1
        lock.unlock()

        if let source {
            source.cancel()
        }
        if let proc, proc.isRunning {
            let pid = proc.processIdentifier
            let hostPGID = getpgrp()
            let childPGID = getpgid(pid)
            if childPGID > 1 && childPGID != hostPGID {
                _ = kill(-childPGID, SIGHUP)
                _ = kill(-childPGID, SIGTERM)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if proc.isRunning || kill(-childPGID, 0) == 0 {
                        _ = kill(-childPGID, SIGKILL)
                    }
                }
            } else {
                proc.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if proc.isRunning {
                        _ = kill(pid, SIGKILL)
                    }
                }
            }
        }
        if !alreadyClosed && proc == nil {
            // No process was active; don't emit a spurious close message.
        }
    }

    private func drainMaster() {
        lock.lock()
        let fd = masterFD
        lock.unlock()
        guard fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                let now = CFAbsoluteTimeGetCurrent()
                if now - windowStart >= Self.windowDuration {
                    windowStart = now
                    bytesInWindow = 0
                    didEmitThrottleNotice = false
                }
                if bytesInWindow < Self.maxBytesPerWindow {
                    let allowed = min(n, Self.maxBytesPerWindow - bytesInWindow)
                    bytesInWindow += allowed
                    onOutput(Data(buffer[0..<allowed]))
                    if allowed < n && !didEmitThrottleNotice {
                        didEmitThrottleNotice = true
                        onOutput(Data("\n[output throttled]\n".utf8))
                    }
                } else if !didEmitThrottleNotice {
                    didEmitThrottleNotice = true
                    onOutput(Data("\n[output throttled]\n".utf8))
                }
            } else if n == 0 {
                handleTermination(exitCode: 0, message: "Shell closed.")
                return
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else if errno == EINTR {
                continue
            } else {
                handleTermination(exitCode: 0, message: "Terminal disconnected.")
                return
            }
        }
    }

    private func handleTermination(exitCode: Int32, message: String) {
        lock.lock()
        guard !didClose else {
            lock.unlock()
            return
        }
        didClose = true
        let source = readSource
        readSource = nil
        process = nil
        masterFD = -1
        lock.unlock()

        source?.cancel()
        onClosed(exitCode, message)
    }
}

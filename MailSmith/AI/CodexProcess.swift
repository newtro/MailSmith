import Foundation

/// One child process to run to completion.
struct ProcessRequest: Sendable, Equatable {
    var executable: URL
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: URL?
    /// Written to the child's stdin, which is then closed. `nil` connects stdin to /dev/null.
    var stdin: Data?

    init(executable: URL, arguments: [String], environment: [String: String],
         workingDirectory: URL? = nil, stdin: Data? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.stdin = stdin
    }
}

struct ProcessResult: Sendable, Equatable {
    var exitCode: Int32
    var stdout: Data
    var stderr: Data

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// The seam between the engine and the operating system, so tests can fake the CLI.
///
/// Contract: runs until the child exits (no timeout). When the calling task is
/// cancelled the child is terminated and `CancellationError` is thrown.
protocol ProcessLaunching: Sendable {
    func run(_ request: ProcessRequest) async throws -> ProcessResult
}

/// Runs a real child process with Foundation's `Process`.
struct SystemProcessLauncher: ProcessLaunching {
    /// How long to keep reading the pipes after the child has exited. A child can
    /// hand its stdout/stderr to a background helper that outlives it; without this
    /// bound we would wait for an end-of-file that never comes. It is not a limit on
    /// how long the child itself may run.
    var drainGrace: TimeInterval = 2

    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        let job = ProcessJob(request: request, drainGrace: drainGrace)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessResult, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try job.runBlocking() })
                }
            }
        } onCancel: {
            job.cancel()
        }
    }
}

private final class ProcessJob: @unchecked Sendable {
    private let request: ProcessRequest
    private let drainGrace: TimeInterval
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    init(request: ProcessRequest, drainGrace: TimeInterval) {
        self.request = request
        self.drainGrace = drainGrace
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        guard let running, running.isRunning else { return }
        running.terminate()
        // A child that ignores SIGTERM must still die when the user cancels.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if running.isRunning { kill(running.processIdentifier, SIGKILL) }
        }
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func runBlocking() throws -> ProcessResult {
        let process = Process()
        process.executableURL = request.executable
        process.arguments = request.arguments
        process.environment = request.environment
        if let directory = request.workingDirectory { process.currentDirectoryURL = directory }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe? = request.stdin == nil ? nil : Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice

        // Both pipes are drained as data arrives, so neither can fill up and block the child.
        let out = PipeCollector(outPipe.fileHandleForReading)
        let err = PipeCollector(errPipe.fileHandleForReading)

        lock.lock()
        if cancelled {
            lock.unlock()
            out.stop(); err.stop()
            throw CancellationError()
        }
        do {
            try process.run()
        } catch {
            lock.unlock()
            out.stop(); err.stop()
            throw error
        }
        self.process = process
        lock.unlock()

        // The parent's copies of the child's ends must be closed or EOF never arrives.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        if let inPipe, let input = request.stdin {
            try? inPipe.fileHandleForReading.close()
            let writer = inPipe.fileHandleForWriting
            // The child may exit without reading everything: get EPIPE, not a fatal SIGPIPE.
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }

        process.waitUntilExit()

        let deadline = DispatchTime.now() + drainGrace
        out.waitForEnd(until: deadline)
        err.waitForEnd(until: deadline)
        out.stop(); err.stop()

        if isCancelled { throw CancellationError() }
        return ProcessResult(exitCode: process.terminationStatus, stdout: out.data, stderr: err.data)
    }
}

private final class PipeCollector: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var buffer = Data()
    private let ended = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        self.handle = handle
        handle.readabilityHandler = { [weak self] readable in
            let chunk = readable.availableData
            guard let self else { return }
            if chunk.isEmpty {
                readable.readabilityHandler = nil
                self.ended.signal()
            } else {
                self.lock.lock()
                self.buffer.append(chunk)
                self.lock.unlock()
            }
        }
    }

    func waitForEnd(until deadline: DispatchTime) {
        _ = ended.wait(timeout: deadline)
    }

    func stop() {
        handle.readabilityHandler = nil
    }

    var data: Data {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }
}

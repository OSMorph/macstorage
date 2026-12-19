import StorageCore
import Synchronization

/// One scan or one roots request seeded with a copy of the current scan's sanitized checks.
public final class RecordingTools: ToolRunning {
    private let base: any ToolRunning
    private let session: Mutex<Diagnostics.Session?>

    public init(_ base: any ToolRunning, initialSession: Diagnostics.Session = .init()) {
        self.base = base
        session = Mutex(initialSession)
    }

    public var cacheSettings: [String: String] { base.cacheSettings }

    /// Take the sanitized session once. Late calls still run, but cannot add to it.
    public func finish() -> Diagnostics.Session? {
        session.withLock { $0.take() }
    }

    public func isInstalled(_ tool: String) -> Bool {
        let start = ContinuousClock.now
        let installed = base.isInstalled(tool)
        let elapsed = start.duration(to: .now)
        session.withLock {
            $0?.record(tool, [], status: installed ? .installed : .missing, elapsed: elapsed)
        }
        return installed
    }

    public func run(_ tool: String, _ arguments: [String], timeout: Duration) async throws -> ToolOutput {
        let start = ContinuousClock.now
        do {
            let output = try await base.run(tool, arguments, timeout: timeout)
            let elapsed = start.duration(to: .now)
            // Shell can return partial output instead of throwing when cancelled.
            let status: ToolCall.Status = Task.isCancelled ? .cancelled : .exit(output.status)
            session.withLock {
                $0?.record(tool, arguments, status: status, elapsed: elapsed, timedOut: output.timedOut,
                           truncated: output.truncated, stdout: output.stdout)
            }
            return output
        } catch {
            let elapsed = start.duration(to: .now)
            let status: ToolCall.Status
            switch error {
            case is CancellationError: status = .cancelled
            case ShellError.toolNotFound: status = .missing
            default: status = .failed
            }
            session.withLock {
                $0?.record(tool, arguments, status: status, elapsed: elapsed)
            }
            throw error
        }
    }
}

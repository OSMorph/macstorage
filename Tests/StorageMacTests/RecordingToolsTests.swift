import StorageCore
import StorageMac
import XCTest

final class RecordingToolsTests: XCTestCase {
    private struct Probe: ToolRunning {
        let events = Events()
        var cacheSettings: [String: String] = [:]
        let answer: @Sendable (String, [String], Duration) async throws -> ToolOutput

        func isInstalled(_ tool: String) -> Bool {
            events.add("lookup \(tool)")
            return tool == "git"
        }

        func run(_ tool: String, _ arguments: [String], timeout: Duration) async throws -> ToolOutput {
            events.add("run \(tool)")
            return try await answer(tool, arguments, timeout)
        }
    }

    private func report(_ session: Diagnostics.Session) throws -> Diagnostics.Report {
        try XCTUnwrap(Diagnostics.report(session, appVersion: "1.0", osVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0),
                                         fullDiskAccess: false, incomplete: false))
    }

    func testForwardsEveryLookupAndResultWithoutExtraChecksOrPrivateText() async throws {
        let outputs = [
            ToolOutput(status: 0, stdout: "PrivateOutput", stderr: "PrivateWarning"),
            ToolOutput(status: 7, stdout: "PrivateFailure", stderr: "PrivateError"),
            ToolOutput(status: 0, stdout: "PrivateTimeout", timedOut: true),
            ToolOutput(status: 0, stdout: "PrivateTruncation", truncated: true),
        ]
        let base = Probe { tool, args, timeout in
            let index = try XCTUnwrap(args.last.flatMap(Int.init))
            XCTAssertEqual(tool, "git")
            XCTAssertEqual(args, ["-C", "/Users/Private Path", "status", String(index)])
            XCTAssertEqual(timeout, .milliseconds(350 + index))
            return outputs[index]
        }
        let scan = RecordingTools(base)
        let start = ContinuousClock.now
        XCTAssertTrue(scan.isInstalled("git"))
        XCTAssertFalse(scan.isInstalled("PrivateTool"))
        for (i, expected) in outputs.enumerated() {
            let result = try await scan.run("git", ["-C", "/Users/Private Path", "status", String(i)], timeout: .milliseconds(350 + i))
            XCTAssertEqual(result.status, expected.status)
            XCTAssertEqual(result.stdout, expected.stdout)
            XCTAssertEqual(result.stderr, expected.stderr)
            XCTAssertEqual(result.timedOut, expected.timedOut)
            XCTAssertEqual(result.truncated, expected.truncated)
            XCTAssertEqual(result.succeeded, i == 0)
        }
        XCTAssertEqual(base.events.all, ["lookup git", "lookup PrivateTool"] + Array(repeating: "run git", count: 4))
        let session = try XCTUnwrap(scan.finish())
        let elapsed = start.duration(to: .now)
        XCTAssertTrue(session.calls.allSatisfy { $0.elapsed > .zero && $0.elapsed <= elapsed })
        XCTAssertEqual(session.calls.map(\.status), [.installed, .missing, .exit(0), .exit(7), .exit(0), .exit(0)])
        XCTAssertEqual(session.calls.suffix(4).map(\.timedOut), outputs.map(\.timedOut))
        XCTAssertEqual(session.calls.suffix(4).map(\.truncated), outputs.map(\.truncated))
        XCTAssertEqual(try report(session).omissionCount, 4)
        XCTAssertFalse(String(reflecting: session).contains("Private"))
    }

    func testMissingToolLaunchErrorAndCancellationAreRethrown() async throws {
        enum Failure: Error { case launch(String) }
        let base = FakeTools([{ line in
            switch line {
            case "go env GOCACHE": throw ShellError.toolNotFound("go")
            case "npm": throw Failure.launch("PrivateFailure")
            default: throw CancellationError()
            }
        }])
        let scan = RecordingTools(base)
        XCTAssertTrue(scan.cacheSettings.isEmpty)
        do { _ = try await scan.run("go", ["env", "GOCACHE"]); XCTFail("Missing tool succeeded") }
        catch ShellError.toolNotFound(let tool) { XCTAssertEqual(tool, "go") }
        do { _ = try await scan.run("npm", []); XCTFail("Launch succeeded") }
        catch Failure.launch(let value) { XCTAssertEqual(value, "PrivateFailure") }
        do { _ = try await scan.run("uv", []); XCTFail("Swallowed cancellation") }
        catch is CancellationError {}
        let session = try XCTUnwrap(scan.finish())
        XCTAssertEqual(base.calls, ["go env GOCACHE", "npm", "uv"])
        XCTAssertEqual(session.calls.map(\.status), [.missing, .failed, .cancelled])
        XCTAssertFalse(String(reflecting: session).contains("PrivateFailure"))
    }

    func testCancelledTaskStillGetsTheUnderlyingResult() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let scan = RecordingTools(Probe { _, _, timeout in
            XCTAssertTrue(Task.isCancelled)
            XCTAssertEqual(timeout, .seconds(60))
            return ToolOutput(status: 15, stdout: "unfinished", stderr: "interrupted", truncated: true)
        })
        let task = Task {
            for await _ in gate {}
            return try await scan.run("brew", ["cleanup", "-n"])
        }
        task.cancel()
        release.finish()
        let result = try await task.value
        XCTAssertEqual(result.status, 15)
        XCTAssertEqual(result.stdout, "unfinished")
        XCTAssertEqual(result.stderr, "interrupted")
        XCTAssertTrue(result.truncated)
        let session = try XCTUnwrap(scan.finish())
        XCTAssertEqual(session.calls.map(\.status), [.cancelled])
        XCTAssertEqual(session.calls.first?.truncated, true)
    }

    func testConcurrentCallsAndRacingFinishesReturnOneCompleteSession() async throws {
        let scan = RecordingTools(Probe { _, args, _ in ToolOutput(status: Int32(args.count), stdout: "") })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 1...64 {
                group.addTask {
                    let result = try await scan.run("git", Array(repeating: "private", count: n))
                    XCTAssertEqual(result.status, Int32(n))
                }
            }
            try await group.waitForAll()
        }
        let sessions = await withTaskGroup(of: Diagnostics.Session?.self) { group in
            for _ in 1...8 { group.addTask { scan.finish() } }
            var finished: [Diagnostics.Session] = []
            for await session in group { if let session { finished.append(session) } }
            return finished
        }
        XCTAssertEqual(sessions.count, 1)
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.calls.map(\.argumentCount).sorted(), Array(1...64))
        for call in session.calls { XCTAssertEqual(call.status, .exit(Int32(call.argumentCount))) }
    }

    func testLateResultsAndDirectCleanupCannotEnterEitherScan() async throws {
        let started = expectation(description: "First scan is running")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let base = Probe { tool, _, _ in
            if tool == "docker" {
                started.fulfill()
                for await _ in gate {}
            }
            return ToolOutput(status: 0, stdout: tool)
        }
        let old = RecordingTools(base)
        XCTAssertTrue(old.isInstalled("git"))
        let pending = Task { try await old.run("docker", ["version"]) }
        await fulfillment(of: [started], timeout: 5)
        let frozen = try XCTUnwrap(old.finish())
        let next = RecordingTools(base)
        _ = try await next.run("npm", ["config", "get", "cache"])
        _ = try await base.run("brew", ["cleanup", "-n"])
        _ = try await base.run("brew", ["cleanup"])
        release.finish()
        let result = try await pending.value
        XCTAssertEqual(result.stdout, "docker")
        XCTAssertFalse(old.isInstalled("go"))
        let late = try await old.run("go", ["env", "GOCACHE"])
        XCTAssertEqual(late.stdout, "go")
        XCTAssertNil(old.finish())
        XCTAssertEqual(frozen.calls.map(\.operation), ["Git"])
        XCTAssertEqual(next.finish()?.calls.map(\.operation), ["npm cache"])
        XCTAssertEqual(base.events.all, ["lookup git", "run docker", "run npm", "run brew", "run brew", "lookup go", "run go"])
    }

    func testSeededRootsRequestIsIndependentOfScanAndLateCancelledRequest() async throws {
        let path = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-PrivatePackage"
        let roots = ["--store", "auto", "--gc", "--print-roots"]
        let output = "/Users/PrivateUser/My project -> \(path)\n"
        let base = FakeTools([{ line in
            switch line {
            case "nix-store --store auto --gc --print-dead": return ToolOutput(status: 0, stdout: path)
            case "nix-store --store auto -q --size \(path)": return ToolOutput(status: 0, stdout: "987\n")
            case "nix-store --store auto --gc --print-roots": return ToolOutput(status: 0, stdout: output, stderr: "PrivateWarning")
            default: XCTFail("Unexpected call"); return nil
            }
        }])
        let scan = RecordingTools(base)
        _ = try await scan.run("nix-store", ["--store", "auto", "--gc", "--print-dead"])
        _ = try await scan.run("nix-store", ["--store", "auto", "-q", "--size", path])
        let seed = try XCTUnwrap(scan.finish())
        let before = try report(seed)

        let started = expectation(description: "First roots request started")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let old = RecordingTools(Probe { tool, args, timeout in
            XCTAssertEqual(tool, "nix-store")
            XCTAssertEqual(args, roots)
            XCTAssertEqual(timeout, .seconds(30))
            started.fulfill()
            for await _ in gate {}
            return ToolOutput(status: 0, stdout: "/PrivateStale -> \(path)")
        }, initialSession: seed)
        let pending = Task { try await old.run("nix-store", roots, timeout: .seconds(30)) }
        await fulfillment(of: [started], timeout: 5)
        let current = RecordingTools(base, initialSession: seed)
        let response = try await current.run("nix-store", roots, timeout: .seconds(30))
        XCTAssertEqual(response.stdout, output)
        XCTAssertEqual(response.stderr, "PrivateWarning")
        let finished = try XCTUnwrap(current.finish())
        XCTAssertNil(current.finish())
        pending.cancel()
        release.finish()
        let late = try await pending.value
        XCTAssertEqual(late.status, 0)
        let cancelled = try XCTUnwrap(old.finish())
        XCTAssertEqual(cancelled.calls.last?.status, .cancelled)
        XCTAssertEqual(try report(cancelled).omissionCount, 1)
        XCTAssertFalse(try report(cancelled).text.contains(" -> "))
        XCTAssertEqual(try report(seed).text, before.text)
        XCTAssertEqual(base.calls.count, 3)
        XCTAssertEqual(finished.calls.map(\.argumentCount), [4, 5, 4])
        let reviewed = try report(finished)
        XCTAssertEqual(reviewed.omissionCount, 0)
        XCTAssertEqual(reviewed.replacementCount, 5)
        XCTAssertTrue(reviewed.text.contains("\n987\n"))
        XCTAssertTrue(reviewed.text.hasSuffix(" -> \(try XCTUnwrap(Parse.paths(before.text).first))\n"))
        XCTAssertFalse(String(reflecting: finished).contains("Private"))
        XCTAssertFalse(String(reflecting: cancelled).contains("Private"))
    }

    func testCapacityStopsCaptureWithoutChangingAnyResult() async throws {
        let path = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-PrivatePackage\n"
        let output = String(repeating: path, count: 1_200)
        let base = FakeTools([{ _ in ToolOutput(status: 0, stdout: output) }])
        let scan = RecordingTools(base)
        for _ in 0..<35 {
            let result = try await scan.run("nix-store", ["--store", "auto", "--gc", "--print-dead"])
            XCTAssertEqual(result.stdout, output)
        }
        let session = try XCTUnwrap(scan.finish())
        XCTAssertEqual(base.calls.count, 35)
        XCTAssertGreaterThan(session.omittedCalls, 0)
        XCTAssertEqual(session.calls.count + session.omittedCalls, 35)
        let reviewed = try report(session)
        XCTAssertGreaterThan(reviewed.replacementCount, 0)
        XCTAssertTrue(reviewed.text.contains("sample limit reached"))
        XCTAssertLessThanOrEqual(reviewed.text.utf8.count, 2_097_152)
        XCTAssertFalse(reviewed.text.contains("PrivatePackage"))

        let request = RecordingTools(base, initialSession: session)
        _ = try await request.run("nix-store", ["--store", "auto", "--gc", "--print-roots"], timeout: .seconds(30))
        let capped = try XCTUnwrap(request.finish())
        XCTAssertEqual(capped.omittedCalls, session.omittedCalls + 1)
        XCTAssertEqual(try report(capped).omissionCount, reviewed.omissionCount + 1)
        XCTAssertLessThanOrEqual(try report(capped).text.utf8.count, 2_097_152)
    }

    func testLanguageCachesUseThreeCustomLocationsThroughShellAndFake() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = ["CARGO_HOME": home.path + "/Private Cargo", "RUSTUP_HOME": home.path + "/Private Rust",
                        "GRADLE_USER_HOME": home.path + "/Private JVM"]
        let paths: [ItemKind: String] = [.cargoRegistry: home.path + "/Private Cargo/registry",
                                         .rustupToolchains: home.path + "/Private Rust/toolchains",
                                         .gradleCaches: home.path + "/Private JVM/caches"]
        for path in paths.values {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 16_384).write(to: URL(fileURLWithPath: path + "/sample"))
        }
        let shell = Shell(tools: ToolLocator(searchPath: [], commandLineToolsInstalled: false, cacheSettings: settings))
        let fake = Probe(cacheSettings: settings) { tool, _, _ in throw ShellError.toolNotFound(tool) }
        for base: any ToolRunning in [shell, fake] {
            let scan = RecordingTools(base)
            let context = ScanContext(tools: scan, home: home.path, fullDiskAccess: false)
            let result = await LanguageCachesProvider().scan(context)
            let items = result.owners.flatMap(\.items)
            XCTAssertEqual(Set(items.map(\.kind)), Set(paths.keys))
            for item in items {
                XCTAssertEqual(item.path, paths[item.kind])
                XCTAssertEqual(item.targets.map(\.id), [try XCTUnwrap(paths[item.kind])])
            }
            let session = try XCTUnwrap(scan.finish())
            XCTAssertEqual(session.calls.count, 12)
            XCTAssertTrue(session.calls.allSatisfy { $0.status == .missing })
            XCTAssertFalse(String(reflecting: session).contains("Private"))
        }
    }
}

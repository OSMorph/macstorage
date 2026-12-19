import XCTest
@testable import StorageCore

final class DiagnosticsTests: XCTestCase {
    private let dead = ["--store", "auto", "--gc", "--print-dead"]
    private let sizes = ["--store", "auto", "-q", "--size"]
    private let roots = ["--store", "auto", "--gc", "--print-roots"]
    private let storeHash = "0123456789abcdfghijklmnpqrsvwxyz"
    private var path: String { "/nix/store/\(storeHash)-private-widget-1.2+doc" }

    private func paths(_ count: Int) -> [String] {
        (0..<count).map { "/nix/store/\(String(format: "%032d", $0))-private-widget-\($0)" }
    }

    private func report(_ session: Diagnostics.Session, version: String = "0.4.0", words: String = "") throws -> Diagnostics.Report {
        try XCTUnwrap(Diagnostics.report(session, appVersion: version,
                                        osVersion: .init(majorVersion: 15, minorVersion: 2, patchVersion: 1),
                                        fullDiskAccess: true, incomplete: false, extraWords: words))
    }

    func testReviewedExamplesRoundTripAndPreserveRelationshipsAcrossCalls() throws {
        let another = path.replacingOccurrences(of: "private-widget-1.2+doc", with: "internal=tool_2")
        let otherHash = path.replacingOccurrences(of: storeHash, with: String(repeating: "b", count: 32))
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .milliseconds(1_234),
                       stdout: [path, another, otherHash, path].joined(separator: "\n") + "\n")
        session.record("nix-store", sizes + [path, another, otherHash, path], status: .exit(0), elapsed: .zero,
                       stdout: "125\n0\n200\n125\n")
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: another)

        let reviewed = try report(session)
        let paths = Parse.paths(reviewed.text)
        let prefix = "/nix/store/" + String(repeating: "x", count: 31)
        XCTAssertEqual(paths, ["1-package-1", "1-package-2", "2-package-1", "1-package-1", "1-package-2"].map { prefix + $0 })
        XCTAssertEqual(Parse.nixSizes(reviewed.text), 450)
        XCTAssertTrue(reviewed.text.contains("\n125\n0\n200\n125\n"))
        XCTAssertTrue(reviewed.text.contains("Nix sizes in bytes (4 paths)"))
        XCTAssertTrue(reviewed.text.contains("1.234 s"))
        XCTAssertEqual(reviewed.replacementCount, 10)
        XCTAssertEqual(reviewed.omissionCount, 0)
        for value in [storeHash, "private-widget", "internal=tool", String(repeating: "b", count: 32)] {
            XCTAssertFalse(reviewed.text.contains(value))
            XCTAssertFalse(String(reflecting: session).contains(value))
        }

        var fresh = Diagnostics.Session()
        fresh.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: another)
        XCTAssertEqual(Parse.paths(try report(fresh).text), [try XCTUnwrap(paths.first)])
    }

    func testDemoKeepsBothSizeRowsAndTheReviewedRedaction() throws {
        let session = Demo.diagnostics()
        let original = try report(session)
        let edited = try report(session, words: "package")
        let prefix = "/nix/store/" + String(repeating: "x", count: 31)
        XCTAssertEqual(Parse.paths(original.text), [prefix + "1-package-1", prefix + "2-package-2"])
        XCTAssertEqual(original.replacementCount, 4)
        XCTAssertEqual(edited.replacementCount, 6)
        XCTAssertFalse(edited.text.contains("package"))
        for review in [original, edited] {
            XCTAssertEqual(review.omissionCount, 1)
            XCTAssertTrue(review.text.contains("Nix dead paths · 4 arguments · exit 0 · 12.000 s\n"))
            XCTAssertTrue(review.text.contains("Nix sizes in bytes (2 paths) · 6 arguments · exit 0 · 4.000 s\n12582912\n4194304\n"))
        }
    }

    func testOnlyExactLocalInvocationsCanProduceSamples() throws {
        var session = Diagnostics.Session()
        var otherCalls: [[String]] = [
            ["--gc", "--print-dead"], ["--gc", "--print-roots"], ["-q", "--size", path],
            dead + ["--extra"], Array(dead.reversed()), ["--store", "auto", "--gc"], ["--store", "auto", "--delete", path],
            ["--store", "other", "--gc", "--print-roots"], ["--store", "other", "--gc", "--print-dead"],
            roots + ["PrivateSearch"], ["--gc", "--print-roots", "--store", "auto"], roots + ["--store", "auto"],
        ]
        otherCalls.append(contentsOf: [
            sizes, sizes + [path, "/Users/Other Person"], sizes + [path, "--remote"], ["--query", "--size", path],
            sizes + Array(repeating: path, count: 1_001),
        ])
        for args in otherCalls {
            session.record("nix-store", args, status: .exit(0), elapsed: .zero, stdout: "\(path)\n4039\n/private -> \(path)\n")
        }
        session.record("/bin/nix-store", dead, status: .exit(0), elapsed: .zero, stdout: path)
        session.record("/bin/nix-store", roots, status: .exit(0), elapsed: .zero, stdout: "/private -> \(path)")
        let reviewed = try report(session)
        XCTAssertEqual(reviewed.omissionCount, otherCalls.count * 3 + 2)
        XCTAssertEqual(reviewed.replacementCount, 0)
        XCTAssertFalse(reviewed.text.contains("Nix dead paths"))
        XCTAssertFalse(reviewed.text.contains("Nix roots"))
        XCTAssertFalse(reviewed.text.contains("Nix sizes"))
        XCTAssertFalse(String(reflecting: session).contains("PrivateSearch"))
        XCTAssertTrue(Parse.paths(reviewed.text).isEmpty)
        XCTAssertEqual(Parse.nixSizes(reviewed.text), 0)

        for prefix in [[], ["--store", "other"], ["--store", "auto", "--store", "auto"]] {
            var scan = Diagnostics.Session()
            scan.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: path)
            scan.record("nix-store", prefix + ["-q", "--size", path], status: .exit(0), elapsed: .zero, stdout: "4039")
            XCTAssertEqual(try report(scan).omissionCount, 1)
            XCTAssertEqual(Parse.nixSizes(try report(scan).text), 0)
        }
    }

    func testRootSamplesRoundTripWithSharedAliasesAndDistinctUTF8Links() throws {
        let link = "/Users/PrivateUser/Work tree/Café/result"
        let decomposed = link.decomposedStringWithCanonicalMapping
        let escaped = #""/Volumes/PrivateDrive/Build \"Secret\"\\out""#
        let other = paths(1)[0]
        let rows = ["\(link) -> \(path)", "\"\(link)\" -> \(path)", "\(decomposed) -> \(path)",
                    "\(escaped) -> \(path)", "{temp:98765} -> \(other)", "\"{temp:98765}\" -> \(other)"]
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: path)
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, stdout: rows.joined(separator: "\n"))
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, stdout: "\(link) -> \(other)\n")
        session.record("nix-store", sizes + [path], status: .exit(0), elapsed: .zero, stdout: "347")

        let reviewed = try report(session)
        let first = try XCTUnwrap(Parse.paths(reviewed.text).first)
        let second = "/nix/store/" + String(repeating: "x", count: 31) + "2-package-2"
        let samples = reviewed.text.split(separator: "\n").filter { $0.contains(" -> ") }
        XCTAssertEqual(samples.count, 7)
        XCTAssertTrue(reviewed.text.contains("Nix roots · 4 arguments · exit 0"))
        XCTAssertTrue(reviewed.text.contains("/root-1 -> \(first)\n\"/root-1\" -> \(first)\n/root-2 -> \(first)\n"))
        XCTAssertTrue(reviewed.text.contains(#""/root-3\"\\" -> "# + first))
        XCTAssertTrue(reviewed.text.contains("/root-1 -> \(second)\n"))
        let parsed = NixRoots.parse(samples.joined(separator: "\n"), home: "")
        XCTAssertEqual(parsed.status, .complete)
        XCTAssertEqual(parsed.groups.map(\.target), [first, second])
        XCTAssertEqual(parsed.groups.map(\.directReferences), [3, 2])
        XCTAssertEqual(parsed.groups.last?.roots.map(\.kind), [.other, .transient])
        XCTAssertEqual(reviewed.replacementCount, 2 + 7 * 3)
        XCTAssertEqual(reviewed.omissionCount, 0)
        XCTAssertEqual(Parse.nixSizes(reviewed.text), 347)
        let retained = String(reflecting: session)
        for secret in ["PrivateUser", "Work tree", "Café", "PrivateDrive", "Secret", "{temp:98765}", storeHash, "private-widget"] {
            XCTAssertFalse(reviewed.text.contains(secret))
            XCTAssertFalse(retained.contains(secret))
        }
        XCTAssertFalse(reviewed.text.contains("98765"))
    }

    func testRootRowsMustParseUnambiguouslyWithinTheRawByteLimit() throws {
        let suffix = " -> \(path)"
        let link = "/" + String(repeating: "a", count: NixRoots.lineBytes.upperBound - suffix.utf8.count - 1)
        let bad = ["", "{censored}" + suffix, "/Hidden -> /Ambiguous" + suffix, "\"/Broken\\q\"" + suffix,
                   "\"/Extra\"junk" + suffix, "/Bad\tControl" + suffix, "/Hidden" + suffix + "/bin",
                   "/Hidden" + suffix + "\r", link + "b" + suffix, "/" + String(repeating: "🧰", count: 5_000) + suffix]
        var session = Diagnostics.Session()
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, stdout: (bad + [link + suffix]).joined(separator: "\n"))
        session.record("nix-store", sizes + [path], status: .exit(0), elapsed: .zero, stdout: "356")
        let reviewed = try report(session)
        XCTAssertTrue(reviewed.text.contains("Output omitted (\(bad.count) rows)\n/root-1 -> /nix/store/"))
        XCTAssertEqual(reviewed.replacementCount, 3)
        XCTAssertEqual(reviewed.omissionCount, bad.count + 1)
        XCTAssertEqual(Parse.nixSizes(reviewed.text), 0)
        XCTAssertFalse(reviewed.text.contains("Hidden"))
        XCTAssertFalse(reviewed.text.contains("🧰"))
    }

    func testMultilineRootOmissionsCountPhysicalRowsWithoutSpendingAliases() throws {
        let targets = paths(2)
        let hidden = "/Invented -> \(targets[0])"
        let rows = [
            "/Before -> \(path)",
            "\"/Private", hidden, "/end\" -> \(path)",
            "\"/Private/" + String(repeating: "x", count: 20_000), #"/escaped\""#, "", hidden, #"/end\\" -> invalid"#,
            "\"/After\" -> \(targets[1])",
            "\"/Unclosed -> \(path)", hidden,
        ]
        var session = Diagnostics.Session()
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, stdout: rows.joined(separator: "\n"))
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, stdout: "/After -> \(targets[1])\n")
        let reviewed = try report(session)
        let prefix = "/nix/store/" + String(repeating: "x", count: 31)
        XCTAssertTrue(reviewed.text.contains("Output omitted (10 rows)\n/root-1 -> \(prefix)1-package-1\n\"/root-2\" -> \(prefix)2-package-2\n"))
        XCTAssertTrue(reviewed.text.hasSuffix("/root-2 -> \(prefix)2-package-2\n"))
        XCTAssertEqual(reviewed.omissionCount, 10)
        XCTAssertEqual(reviewed.replacementCount, 9)
    }

    func testCappedRootRowsSpendNeitherLinkNorTargetAliases() throws {
        let targets = paths(2)
        var session = Diagnostics.Session()
        // 1,000 plain 65-byte examples plus 8 quoted 67-byte examples fit exactly.
        let plain = String(repeating: "/Private -> \(path)\n", count: 1_000)
        let quoted = String(repeating: "\"/Private\" -> \(path)\n", count: 8)
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero,
                       stdout: plain + quoted + "/Dropped -> \(targets[0])\n/Private -> \(path)")
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, stdout: "/Next -> \(targets[1])")
        let reviewed = try report(session)
        let samples = reviewed.text.split(separator: "\n").filter { $0.contains(" -> ") }
        XCTAssertEqual(samples.count, 1_009)
        XCTAssertEqual(samples.dropLast().reduce(0) { $0 + $1.utf8.count + 1 }, 65_536)
        XCTAssertTrue(reviewed.text.hasSuffix("/root-2 -> /nix/store/" + String(repeating: "x", count: 31) + "2-package-2\n"))
        XCTAssertTrue(reviewed.text.contains("Output omitted (2 rows) · sample limit reached"))
        XCTAssertEqual(reviewed.omissionCount, 2)
        XCTAssertEqual(reviewed.replacementCount, 1_009 * 3)
    }

    func testUnknownAndNonNixOutputIsNeverRetained() throws {
        let sentinels = [
            "/Users/qa-sentinel/Library/Application Support/SecretBox", "/Users/lx/projects/hidden-file",
            "/Volumes/External Drive", "host-sentinel.local", "Project Sentinel", "EmployerSentinel", "机器名ü",
            "registry.example.invalid/team/hidden-image", "private-context", "private-machine", "git@hidden:team/repo.git",
            "https://private.invalid/secret", "you@example.invalid", "10.44.55.6", "AB44DB11-07A7-4B8A-A7F7-821224B09595",
            "CARGO_HOME=hidden", "ErrorSentinel", "DEV_SECRET=42", path,
        ]
        let raw = sentinels.joined(separator: " ")
        let checks: [(String, [String], String)] = [
            ("docker", ["--context", raw, "images", "--no-trunc", "--format", "{{json .}}"], "Docker images"),
            ("podman", ["--connection", raw, "system", "df", "--format", "{{json .}}"], "Podman disk usage"),
            ("git", ["-C", raw, "status", "--porcelain=v1", "--branch"], "Git status"),
            ("go", ["env", "GOCACHE"], "Go build cache"), ("npm", ["config", "get", "cache"], "npm cache"),
            ("brew", ["cleanup", "-n"], "Homebrew cleanup preview"),
            ("xcrun", ["simctl", "list", "devices", "unavailable", "-j"], "Unavailable simulators"),
            ("UnknownSentinel", [raw], "Other check"),
        ]
        var session = Diagnostics.Session()
        for (tool, args, _) in checks {
            session.record(tool, args, status: .exit(0), elapsed: .milliseconds(7), stdout: "\(raw)\n\(path)\n")
        }
        let reviewed = try report(session)
        XCTAssertEqual(session.calls.map(\.operation), checks.map { $0.2 })
        XCTAssertTrue(reviewed.text.contains("Git status · 5 arguments · exit 0 · 0.007 s\nOutput omitted (2 rows)"))
        XCTAssertEqual(reviewed.omissionCount, checks.count * 2)
        XCTAssertEqual(reviewed.replacementCount, 0)
        let retained = String(reflecting: session)
        for secret in sentinels + ["UnknownSentinel", "qa-sentinel", "SecretBox", "hidden-file", "lx", storeHash, "private-widget"] {
            XCTAssertFalse(retained.contains(secret))
            XCTAssertFalse(reviewed.text.contains(secret))
        }
    }

    func testNoSamplesFromFailuresTimeoutsOrTruncation() throws {
        var session = Diagnostics.Session()
        for status: ToolCall.Status in [.exit(9), .failed, .cancelled, .missing] {
            session.record("nix-store", dead, status: status, elapsed: .seconds(1), stdout: path + "\nerrorSentinel")
            session.record("nix-store", roots, status: status, elapsed: .zero, stdout: "/private -> \(path)")
        }
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, timedOut: true, stdout: "/private -> \(path)")
        session.record("nix-store", roots, status: .exit(0), elapsed: .zero, truncated: true, stdout: "/private -> \(path)")
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, timedOut: true, stdout: path)
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, truncated: true, stdout: path + "\n" + path)
        session.record("nix-store", sizes + [path], status: .exit(0), elapsed: .zero, truncated: true, stdout: "12345")
        session.record("git", [], status: .installed, elapsed: .zero)
        session.record("go", [], status: .missing, elapsed: .zero)
        let reviewed = try report(session)
        XCTAssertEqual(reviewed.omissionCount, 18)
        XCTAssertEqual(reviewed.replacementCount, 0)
        for label in ["exit 9", "failed", "cancelled", "not installed", "timed out", "truncated", "Git · 0 arguments · installed"] {
            XCTAssertTrue(reviewed.text.contains(label))
        }
        XCTAssertTrue(reviewed.text.contains("Go · 0 arguments · not installed"))
        XCTAssertFalse(reviewed.text.contains("Go build cache"))
        XCTAssertTrue(Parse.paths(reviewed.text).isEmpty)
        XCTAssertFalse(reviewed.text.contains("errorSentinel"))
        XCTAssertFalse(reviewed.text.contains("12345"))
    }

    func testMalformedRowsAndLongUnicodeLineOmittedWhole() throws {
        let bad = [
            String(repeating: "🧰", count: 70_000), "", path + "/bin", " " + path, path + " extra", path + "\u{0}",
            path + "\r", path + "\t", path + "é", path + "\u{2028}" + path, "'\(path)'", path + String(repeating: "a", count: 250),
            "/nix/store/\(storeHash)-", "/nix/store/\(storeHash)-.", "/nix/store/\(storeHash.dropFirst())-hidden",
            "/nix/store/e\(storeHash.dropFirst())-hidden", "/nix/store/\(storeHash.uppercased())-hidden",
        ]
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: (bad + [path]).joined(separator: "\n"))
        let reviewed = try report(session)
        XCTAssertEqual(reviewed.omissionCount, bad.count)
        XCTAssertTrue(reviewed.text.contains("Output omitted (\(bad.count) rows)"))
        XCTAssertEqual(Parse.paths(reviewed.text).count, 1)
        XCTAssertEqual(reviewed.replacementCount, 2)
        XCTAssertFalse(reviewed.text.contains("🧰"))
        XCTAssertFalse(reviewed.text.contains(storeHash))
        XCTAssertEqual(String(decoding: reviewed.text.utf8, as: UTF8.self), reviewed.text)
    }

    func testLargestSizeBatchKeepsEveryRowAndExactByteCount() throws {
        var session = Diagnostics.Session()
        let batch = paths(1_000)
        let rows = String(repeating: "0\n", count: 999) + "\(Int64.max)"
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: batch.joined(separator: "\n"))
        session.record("nix-store", sizes + batch, status: .exit(0), elapsed: .zero, stdout: rows)
        let reviewed = try report(session)
        XCTAssertEqual(reviewed.omissionCount, 0)
        XCTAssertEqual(Parse.paths(reviewed.text).count, 1_000)
        XCTAssertTrue(reviewed.text.contains("Nix sizes in bytes (1000 paths) · 1004 arguments"))
        XCTAssertTrue(reviewed.text.hasSuffix(rows + "\n"))
        XCTAssertEqual(Parse.nixSizes(reviewed.text), Int64.max)
    }

    func testSizeSumAcrossBatchesAcceptsExactMaximumAndOmitsOverflow() throws {
        let inputs = paths(1_001)
        let rows = String(repeating: "0\n", count: 999) + "\(Int64.max - 1)\n"
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: inputs.joined(separator: "\n"))
        session.record("nix-store", sizes + inputs.prefix(1_000), status: .exit(0), elapsed: .zero, stdout: rows)
        for last in [1, 2] {
            var copy = session
            copy.record("nix-store", sizes + inputs.suffix(1), status: .exit(0), elapsed: .zero, stdout: "\(last)")
            let reviewed = try report(copy)
            XCTAssertTrue(reviewed.text.contains("Nix sizes in bytes (1 path)"))
            XCTAssertEqual(reviewed.omissionCount, last == 1 ? 0 : 1)
            XCTAssertEqual(Parse.nixSizes(reviewed.text), last == 1 ? Int64.max : Int64.max - 1)
        }
    }

    func testSizesRequireRetainedPathsInArgumentOrder() throws {
        let inputs = paths(3)
        let a = inputs[0], b = inputs[1], c = inputs[2]
        for (rows, retained) in [([], 0), ([a, " " + b, c], 2), ([a, c, " " + b], 2), ([a, c, b], 3)] {
            var session = Diagnostics.Session()
            session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: rows.joined(separator: "\n"))
            session.record("nix-store", sizes + inputs, status: .exit(0), elapsed: .zero, stdout: "104\n202\n303\n")
            let reviewed = try report(session)
            XCTAssertEqual(Parse.paths(reviewed.text).count, retained)
            XCTAssertEqual(Parse.nixSizes(reviewed.text), 0)
            XCTAssertEqual(reviewed.omissionCount, 3 + rows.count - retained)
        }
    }

    func testSizeGapsAndConflictingRepeatedPathsCannotShiftLaterSamples() throws {
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: "\(path)\n\(path)\n\(path)")
        for first in ["7\n8", "7\ninvalid", ""] {
            var copy = session
            copy.record("nix-store", sizes + [path, path], status: .exit(0), elapsed: .zero, stdout: first)
            copy.record("nix-store", sizes + [path], status: .exit(0), elapsed: .zero, stdout: "7")
            let reviewed = try report(copy)
            XCTAssertEqual(Parse.nixSizes(reviewed.text), 0)
            XCTAssertEqual(reviewed.omissionCount, first.split(separator: "\n").count + 1)
        }
        session.record("nix-store", sizes + [path, path], status: .exit(0), elapsed: .zero, stdout: "7\n7")
        session.record("nix-store", sizes + [path], status: .exit(0), elapsed: .zero, stdout: "8")
        let reviewed = try report(session)
        XCTAssertEqual(Parse.nixSizes(reviewed.text), 14)
        XCTAssertEqual(reviewed.omissionCount, 1)
    }

    func testCappedDeadListKeepsOnlyCompleteAlignedSizeBatches() throws {
        let inputs = paths(30_496)
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: inputs.joined(separator: "\n"))
        for start in stride(from: 0, to: inputs.count, by: 1_000) {
            let batch = inputs[start...].prefix(1_000)
            session.record("nix-store", sizes + batch, status: .exit(0), elapsed: .zero,
                           stdout: String(repeating: "1\n", count: batch.count))
        }
        let reviewed = try report(session)
        let retained = Parse.paths(reviewed.text).count
        XCTAssertEqual(retained, 1_169)
        XCTAssertEqual(Parse.nixSizes(reviewed.text), 1_000)
        XCTAssertEqual(reviewed.omissionCount, inputs.count - retained + inputs.count - 1_000)
    }

    func testSizesRequireCanonicalNonnegativeBytesAndCompleteBatch() throws {
        let invalid = ["+1", "-1", "01", " 3", "1\t", "4.0", "９", "9223372036854775808", "wrong"]
        let batches = [(2, "1\n", 1), (2, "7\n\n", 2), (2, "23\nwrong\n", 2),
                       (2, "10\n20\n30\n", 3), (2, "\(Int64.max)\n1\n", 2)]
        for (count, output, omitted) in invalid.map({ (1, $0, 1) }) + batches {
            let inputs = paths(count)
            var session = Diagnostics.Session()
            session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: inputs.joined(separator: "\n"))
            session.record("nix-store", sizes + inputs, status: .exit(0), elapsed: .zero, stdout: output)
            let reviewed = try report(session)
            XCTAssertEqual(reviewed.omissionCount, omitted)
            XCTAssertFalse(reviewed.text.contains("wrong"))
            XCTAssertFalse(reviewed.text.split(separator: "\n").contains { Int64($0) != nil })
        }
    }

    func testOnlyShippedDevelopmentVersionsAcceptSuffixes() throws {
        for version in ["0.0.0-dev", "0.0.0-local"] {
            XCTAssertTrue(try report(.init(), version: version).text.hasPrefix("MacStorage \(version) ·"))
        }
        for version in ["0.0.0-PrivateBuild", "0.0.0-local-extra", "1.0.0-dev", "0.0.0-DEV"] {
            XCTAssertTrue(try report(.init(), version: version).text.hasPrefix("MacStorage unknown ·"))
        }
    }

    func testSummaryAndEditsUseOnlyReviewedValue() throws {
        var session = Diagnostics.Session()
        session.record("docker", [], status: .missing, elapsed: .zero)
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: path)
        let baseline = try report(session)
        XCTAssertTrue(baseline.text.contains("MacStorage 0.4.0 · macOS 15.2.1\nFull Disk Access on · Scan complete"))
        let edited = try report(session, words: "docker, PACKAGE, MacStorage")
        XCTAssertEqual(edited.replacementCount, 5)
        XCTAssertFalse(edited.text.contains("Docker"))
        XCTAssertFalse(edited.text.contains("package"))
        XCTAssertFalse(edited.text.contains("MacStorage"))
        let changed = try report(session, words: "Access")
        XCTAssertTrue(changed.text.contains("Docker"))
        XCTAssertFalse(changed.text.contains("Access"))
        XCTAssertEqual(try report(session).text, baseline.text)

        let incomplete = try XCTUnwrap(Diagnostics.report(session, appVersion: "1.0\nSecretVersion",
            osVersion: .init(majorVersion: -1, minorVersion: 1, patchVersion: 0), fullDiskAccess: false, incomplete: true))
        XCTAssertTrue(incomplete.text.contains("MacStorage unknown · macOS unknown\nFull Disk Access off · Scan incomplete"))
        XCTAssertFalse(incomplete.text.contains("SecretVersion"))
    }

    func testPerCallLimitNeverClipsAnIdentifier() throws {
        var session = Diagnostics.Session()
        session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: String(repeating: path + "\n", count: 2_000))
        let reviewed = try report(session)
        let paths = Parse.paths(reviewed.text)
        let row = try XCTUnwrap(paths.first)
        XCTAssertEqual(Set(paths), [row])
        XCTAssertEqual(paths.count, 65_536 / (row.utf8.count + 1))
        XCTAssertTrue(reviewed.text.hasSuffix(row + "\n"))
        XCTAssertTrue(reviewed.text.contains("sample limit reached"))
        XCTAssertEqual(reviewed.replacementCount, paths.count * 2)
        XCTAssertEqual(reviewed.omissionCount, 2_000 - paths.count)
        let edited = try report(session, words: "x")
        XCTAssertFalse(edited.text.lowercased().contains("x"))
        XCTAssertLessThanOrEqual(edited.text.utf8.count, reviewed.text.utf8.count)
    }

    func testRejectedPathDoesNotConsumeAnAlias() throws {
        let b = "/nix/store/\(String(repeating: "b", count: 32))-second"
        let c = "/nix/store/\(String(repeating: "c", count: 32))-third"
        let prefix = String(repeating: path + "\n", count: 1_213)
        for rejected in [path, b] {
            var session = Diagnostics.Session()
            session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: prefix + rejected)
            session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: c)
            let reviewed = try report(session)
            XCTAssertEqual(reviewed.omissionCount, 1)
            XCTAssertTrue(reviewed.text.hasSuffix("x2-package-2\n"))
        }
    }

    func testSessionLimitCountsMetadataAndExtraWordsEvenAtCapacity() throws {
        var session = Diagnostics.Session()
        let rows = String(repeating: path + "\n", count: 1_200)
        for _ in 0..<35 {
            session.record("nix-store", dead, status: .exit(0), elapsed: .zero, stdout: rows)
        }
        let full = try report(session)
        XCTAssertGreaterThan(full.text.utf8.count, 2_097_152 - 1_024)
        XCTAssertLessThanOrEqual(full.text.utf8.count, 2_097_152)
        XCTAssertTrue(full.text.hasSuffix("\n"))
        XCTAssertGreaterThan(session.omittedCalls, 0)
        XCTAssertEqual(full.omissionCount, session.omittedCalls + session.calls.count * 1_200 - full.replacementCount / 2)
        let edited = try report(session, words: "1")
        XCTAssertFalse(edited.text.contains("1"))
        XCTAssertLessThanOrEqual(edited.text.utf8.count, 2_097_152)
        XCTAssertGreaterThan(edited.replacementCount, full.replacementCount)
        XCTAssertEqual(edited.omissionCount, full.omissionCount)
    }

    func testMetadataAloneIsBoundedAndOmittedCallsAreCounted() throws {
        var session = Diagnostics.Session()
        for _ in 0..<40_000 {
            session.record("git", ["-C", "Secret", "status"], status: .exit(7), elapsed: .seconds(15), timedOut: true, truncated: true)
        }
        let reviewed = try report(session)
        XCTAssertGreaterThan(session.omittedCalls, 0)
        XCTAssertEqual(reviewed.omissionCount, 40_000 - session.calls.count)
        XCTAssertTrue(reviewed.text.contains("Checks omitted \(reviewed.omissionCount)"))
        XCTAssertLessThanOrEqual(reviewed.text.utf8.count, 2_097_152)
        XCTAssertFalse(reviewed.text.contains("Secret"))
    }
}

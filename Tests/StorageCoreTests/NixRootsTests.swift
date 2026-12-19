import XCTest
import StorageCore

final class NixRootsTests: XCTestCase {
    private let home = "/Users/USER"
    private let tools = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-sample-tools-1.2"
    private let system = "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-sample-system-2"

    private func fixture() throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "nix-roots.txt", withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testZeroByteDeadPathsRequireATargetForCleanupBeforeAndAfterReload() throws {
        for targets in [[], [Target(tools)]] {
            let dead = Rules.item(Fact(.nixDeadPaths, onDisk: .bytes(0), targets: targets, counts: ["paths": targets.count]))
            let owner = Owner(id: "nix", name: "Nix", kind: .developerTools, location: "/nix", items: [dead])
            let fresh = Snapshot(date: Demo.scanDate, scanDuration: 1,
                                 disk: .init(total: 100, free: 50, purgeable: 0, dataVolumeUsed: 50), owners: [owner], coverage: [])
            let saved = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(fresh))
            for scan in [fresh, saved.migrated()] {
                let item = try XCTUnwrap(scan.owner("nix")?.items.first)
                XCTAssertEqual(item.onDisk, .bytes(0))
                XCTAssertEqual(item.reclaimable, .bytes(0))
                XCTAssertEqual(item.tier, .safe)
                XCTAssertEqual(item.action, .runOnTargets(Command("nix-store", ["--store", "auto", "--delete"]), .mac))
                XCTAssertFalse(item.explanation.contains(Rules.nixRescanMessage))
                XCTAssertTrue(Accounting(scan).userRunItems(tier: .safe).isEmpty)

                let plan = CleanupPlan(snapshot: scan, selected: [item.id], picks: [:], previewTime: scan.date)
                if targets.isEmpty {
                    XCTAssertFalse(item.isAutomaticCleanup)
                    XCTAssertTrue(plan.steps.isEmpty)
                } else {
                    XCTAssertTrue(item.isAutomaticCleanup)
                    XCTAssertEqual(plan.steps.map(\.approvedTargets), [targets])
                    XCTAssertEqual(plan.steps.first?.expectedBytes, 0)
                }
            }
        }
    }

    func testMixedListingKeepsBothDirectionsAndCountsDistinctDirectReferences() throws {
        let listing = NixRoots.parse(try fixture(), home: home)
        XCTAssertEqual(listing.status, .partial)
        XCTAssertEqual(listing.groups.map(\.target), [tools, system])
        XCTAssertEqual(listing.groups.map(\.title), ["sample-tools-1.2", "sample-system-2"])
        XCTAssertEqual(listing.groups.map(\.directReferences), [4, 3])
        let work = "\(home)/Work tree/result"
        let first = try XCTUnwrap(listing.groups.first)
        XCTAssertEqual(first.roots.map(\.link), [
            #"/Users/USER/Build "A"\out/result"#, work, "/nix/var/nix/profiles/per-user/USER/profile-7-link", "{temp:123}",
        ])
        XCTAssertEqual(first.roots.map(\.kind), [.resultLink, .resultLink, .profileGeneration, .transient])
        let second = try XCTUnwrap(listing.groups.last)
        XCTAssertEqual(second.roots.map(\.link), [work, "/nix/var/nix/profiles/system-42-link", "/var/example/custom"])
        XCTAssertEqual(second.roots.map(\.kind), [.resultLink, .systemGeneration, .other])
    }

    func testSearchKeepsWholeMatchingGroupsInStableOrder() throws {
        let text = try fixture()
        let listing = NixRoots.parse(text, home: home)
        XCTAssertEqual(NixRoots.parse(text.split(separator: "\n").reversed().joined(separator: "\n"), home: home), listing)
        XCTAssertEqual(listing.filtered(""), listing.groups)
        XCTAssertEqual(listing.filtered("WORK tree"), listing.groups)
        XCTAssertEqual(listing.filtered("profile-7").map(\.directReferences), [4])
        XCTAssertEqual(listing.filtered(#""A"\out"#).map(\.target), [tools])
        XCTAssertEqual(listing.filtered("SAMPLE-SYSTEM").map(\.target), [system])
        XCTAssertEqual(listing.filtered("/store/aaaa").map(\.target), [tools])
        XCTAssertTrue(listing.filtered("censored").isEmpty)
        XCTAssertEqual(listing.status, .partial)
    }

    func testHomeBoundaryAndByteDistinctSpellingsSurviveGroupingAndSelection() throws {
        let composed = "\(home)/caf\u{e9}", decomposed = "\(home)/cafe\u{301}"
        let links = ["\(home)2/result", composed, "/A/result", decomposed, composed, home]
        let text = links.map { "\($0) -> \(tools)" }.joined(separator: "\n")
        let listing = NixRoots.parse(text, home: home)
        XCTAssertEqual(listing.status, .complete)
        let group = try XCTUnwrap(listing.groups.first)
        let ordered = [home, decomposed, composed, "/A/result", "\(home)2/result"]
        XCTAssertEqual(group.roots.map { Array($0.link.utf8) }, ordered.map { Array($0.utf8) })
        XCTAssertEqual(Set(group.roots.map(\.id)).count, ordered.count)
        XCTAssertEqual(NixRoots.parse(text, home: home + "/"), listing)
    }

    func testOnlyCleanBlankSuccessMeansNoRoots() {
        for blank in ["", "\n", "  \n\n "] {
            XCTAssertEqual(NixRoots.parse(blank, home: home).status, .empty)
            XCTAssertEqual(NixRoots.parse(blank, home: home, incomplete: true), .unavailable)
        }
        let valid = "/example -> \(tools)"
        let good = NixRoots.parse("\n\(valid)\n\(valid)\n", home: home)
        XCTAssertEqual(good.status, .complete)
        XCTAssertEqual(good.groups.first?.directReferences, 1)
        let warning = NixRoots.parse(valid, home: home, incomplete: true)
        XCTAssertEqual(warning.status, .partial)
        XCTAssertEqual(warning.groups, good.groups)
        for bad in ["{censored} -> \(tools)", #""{censored}""# + " -> \(tools)", "bad\nanother bad", "\t", "\r"] {
            XCTAssertEqual(NixRoots.parse(bad, home: home), .unavailable)
            let mixed = NixRoots.parse("\(valid)\n\(bad)", home: home)
            XCTAssertEqual(mixed.status, .partial)
            XCTAssertEqual(mixed.groups, good.groups)
        }
    }

    func testStrictPhysicalLineRejectsAmbiguityAndBrokenEscaping() throws {
        let valid = try XCTUnwrap(NixRoots.parseLine(#""/a\\b\"c ""# + " -> \(tools)"))
        XCTAssertEqual(valid.link, #"/a\b"c "#)
        XCTAssertEqual(valid.target, tools)
        for link in [
            "", "/", "relative", " /leading", "/trailing ", "/dir/", "//double", "/a/../b", "/./b",
            "'/single'", #""relative""#, #""/open"#, #"/close""#, #""/bad"quote""#, #""/dangling\""#,
            #""/bad\q""#, #""/bad\/escape""#, #"/unquoted\escape"#, "/a -> /b", #""/a -> /b""#,
            "{other:123}", "{temp:}", "{temp:+1}", "{temp:user}", "{temp:12}extra", "warning: /path",
        ] {
            XCTAssertNil(NixRoots.parseLine("\(link) -> \(tools)"), link)
        }
        for separator in ["->", " ->", "-> ", " ->  ", "\t->\t", " → "] {
            XCTAssertNil(NixRoots.parseLine("/root\(separator)\(tools)"))
        }
        for control in ["\0", "\t", "\n", "\r", "\u{1b}", "\u{7f}", "\u{85}", "\u{2028}", "\u{2029}", "\u{202e}", "\u{fffd}"] {
            XCTAssertNil(NixRoots.parseLine("/left\(control)right -> \(tools)"))
            XCTAssertNil(NixRoots.parseLine("\"/left\(control)right\" -> \(tools)"))
            XCTAssertNil(NixRoots.parseLine("/example -> \(tools)\(control)"))
        }
        XCTAssertEqual(NixRoots.parse("/one\u{2028}/two -> \(tools)\r\n/three -> \(tools)\r", home: home), .unavailable)
    }

    func testEmbeddedLinesInQuotedLinksNeverBecomeReferences() {
        let before = "/before -> \(tools)", after = "\"/after\" -> \(tools)"
        let hidden = "/invented -> \(system)"
        for span in [
            "\"/tmp/x\n\(hidden)\n/end\" -> \(tools)",
            #""/tmp/\\\""# + "\n\(hidden)\n" + #"/end\\""# + " -> \(tools)",
            "\"/bad\\q -> \(tools)\n\(hidden)\n\" -> invalid",
            "\"/" + String(repeating: "a", count: 20_000) + "\n\(hidden)\n/end\" -> \(tools)",
        ] {
            XCTAssertEqual(NixRoots.parse(span, home: home), .unavailable)
            let mixed = NixRoots.parse("\(before)\n\(span)\n\(after)", home: home)
            XCTAssertEqual(mixed.status, .partial)
            XCTAssertEqual(mixed.groups.map(\.target), [tools])
            XCTAssertEqual(mixed.groups.first?.roots.map(\.link), ["/after", "/before"])
        }
        let open = "\"/unfinished -> \(tools)\n\(hidden)"
        XCTAssertEqual(NixRoots.parse(open, home: home), .unavailable)
        let mixed = NixRoots.parse("\(before)\n\(open)", home: home)
        XCTAssertEqual(mixed.status, .partial)
        XCTAssertEqual(mixed.groups.map(\.target), [tools])
        XCTAssertEqual(mixed.groups.first?.roots.map(\.link), ["/before"])
    }

    func testOneTopLevelStoreTargetWithExactHashAndName() {
        let prefix = "/nix/store/", hash = "0123456789abcdfghijklmnpqrsvwxyz"
        let stem = "\(prefix)\(hash)-"
        let longest = stem + String(repeating: "x", count: 211)
        for good in [longest, stem + "a", stem + "Z9+-._?="] {
            XCTAssertEqual(NixRoots.parseLine("/x -> \(good)")?.target, good)
        }
        for bad in [
            "", "/other/\(hash)-a", "\(prefix)short-package", "\(prefix)\(hash.dropFirst())-a",
            "\(prefix)e\(hash.dropFirst())-a", "\(prefix)\(hash.uppercased())-a", "\(prefix)\(hash)a",
            stem, stem + ".", stem + ".hidden", stem + "bad name", stem + "é", stem + "x:y", longest + "x",
            tools + "/", tools + "/bin", tools + " ", tools + " " + system, "\"\(tools)\"", tools + " -> " + system,
        ] {
            XCTAssertNil(NixRoots.parseLine("/root -> \(bad)"), bad)
        }
    }

    func testClassificationRequiresRecognizedLocationsAndForms() {
        for path in ["/nix/var/nix/profiles/default-9-link", "/nix/var/nix/profiles/per-user/USER/profile-17-link",
                     "\(home)/.local/state/nix/profiles/profile-1-link"] {
            XCTAssertEqual(NixRoots.kind(of: path, home: home), .profileGeneration)
        }
        for path in ["/tmp/system-42-link", "/nix/var/nix/profiles/system-active-link", "/tmp/profile-4-link",
                     "/nix/var/nix/profiles/per-user/USER/other-1-link", "\(home)2/.local/state/nix/profiles/profile-3-link",
                     "/work/result-old", "/tmp/{temp:123}", "/proc/123/exe", "{unknown:123}"] {
            XCTAssertEqual(NixRoots.kind(of: path, home: home), .other, path)
        }
        XCTAssertEqual(NixRoots.parseLine("\"{temp:456}\" -> \(tools)")?.link, "{temp:456}")
    }

    func testProfileClassificationPreservesExactComponentBoundaries() {
        let state = "\(home)/.local/state/nix/profiles/"
        let users = "/nix/var/nix/profiles/per-user/"
        for link in [state + "\u{301}profile-1-link", users + "u/\u{301}/profile-2-link",
                     users + "abc/\u{301}def/profile-2-link"] {
            XCTAssertEqual(NixRoots.kind(of: link, home: home), .other, link)
        }
        for link in [state + "profile-1-link", users + "u\u{301}/profile-2-link"] {
            XCTAssertEqual(NixRoots.kind(of: link, home: home + "/"), .profileGeneration, link)
        }
    }

    func testLongLinkAndManySharedReferencesSurviveAnOversizedRow() throws {
        let link = "/" + String(repeating: "long component/", count: 200) + "result"
        let oversized = "/" + String(repeating: "x", count: 100_000) + " -> \(tools)"
        let others = (1...2_000).map { "/some/shared/path/\($0) -> \(tools)" }
        let text = (["\(link) -> \(tools)", oversized] + others).joined(separator: "\n")
        let listing = NixRoots.parse(text, home: home)
        XCTAssertEqual(listing.status, .partial)
        let group = try XCTUnwrap(listing.groups.first)
        XCTAssertEqual(group.directReferences, 2_001)
        XCTAssertEqual(group.roots.first?.link, link)
    }
}

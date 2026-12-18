import XCTest
@testable import StorageCore

final class ScrubberTests: XCTestCase {
    private func makeScrubber() -> Scrubber {
        Scrubber(home: "/Users/jdoe", userName: "jdoe", hostNames: ["jdoe-mbp", "Jane's MacBook Pro"])
    }

    func testHomePathKeepsKnownComponentsAndHidesProjects() {
        let s = makeScrubber()
        let out = s.scrub("/Users/jdoe/Documents/projects/acme-billing/node_modules 1.2G")
        XCTAssertEqual(out, "/Users/USER/Documents/projects/dir-1/node_modules 1.2G")
    }

    func testSameFolderGetsSamePlaceholder() {
        let s = makeScrubber()
        let out = s.scrub("/Users/jdoe/src/acme/a\n/Users/jdoe/src/acme/b\n/Users/jdoe/src/other")
        XCTAssertEqual(out, "/Users/USER/src/dir-1/dir-2\n/Users/USER/src/dir-1/dir-3\n/Users/USER/src/dir-4")
    }

    func testDatedWorktreeKeepsItsDate() {
        let s = makeScrubber()
        let out = s.scrub("/Users/jdoe/Documents/projects/acme-worker-20261006")
        XCTAssertEqual(out, "/Users/USER/Documents/projects/dir-1-20261006")
    }

    func testSpacedLibraryNamesSurvive() {
        let s = makeScrubber()
        let out = s.scrub("/Users/jdoe/Library/Application Support/AcmeCorpAgent/cache.db")
        XCTAssertEqual(out, "/Users/USER/Library/Application Support/dir-1/cache.db")
    }

    func testDockerVMDiskPathIsKept() {
        let s = makeScrubber()
        let path = "/Users/jdoe/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
        XCTAssertEqual(s.scrub(path), "/Users/USER/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")
    }

    func testSimilarHomePrefixIsNotTreatedAsHome() {
        let s = makeScrubber()
        XCTAssertEqual(s.scrub("/Users/jdoe2/x"), "/Users/jdoe2/x")
    }

    func testLearnedImageNamesAreReplaced() {
        let s = makeScrubber()
        s.learn("registry.acme.io/team/avworker", as: "image")
        s.learn("postgres", as: "image")          // official images are harmless
        let out = s.scrub("registry.acme.io/team/avworker   test-20261003   1.2GB\npostgres 16 400MB")
        XCTAssertEqual(out, "image-1   test-20261003   1.2GB\npostgres 16 400MB")
    }

    func testRedactedWordsAreCaseInsensitive() {
        let s = makeScrubber()
        s.redact(["Acme"])
        XCTAssertEqual(s.scrub("ACME internal tool, acme.io"), "redacted-1 internal tool, redacted-1.io")
    }

    func testUserHostEmailUUIDAndIP() {
        let s = makeScrubber()
        let input = "jdoe on jdoe-mbp (Jane's MacBook Pro) jane@acme.io 6F9619FF-8B86-D011-B42D-00C04FC964FF 192.168.1.20 127.0.0.1"
        let out = s.scrub(input)
        XCTAssertEqual(out, "USER on HOST (HOST) email-1 uuid-1 ip-1 127.0.0.1")
    }

    func testURLsAndGitRemotes() {
        let s = makeScrubber()
        let out = s.scrub("origin git@github.com:acme/billing.git (fetch)\nhttps://git.acme.io/x/y\nunix:///Users/jdoe/.orbstack/run/docker.sock")
        XCTAssertEqual(out, "origin url-1 (fetch)\nurl-2\nunix:///Users/USER/.orbstack/run/docker.sock")
    }

    func testVolumes() {
        let s = makeScrubber()
        XCTAssertEqual(s.scrub("/Volumes/Acme Backup and /Volumes/Macintosh HD"), "/Volumes/volume-1 Backup and /Volumes/Macintosh HD")
    }

    func testSummaryCountsWithoutOriginals() {
        let s = makeScrubber()
        _ = s.scrub("/Users/jdoe/src/acme jdoe")
        XCTAssertEqual(s.lastSummary["path"], 1)
        XCTAssertEqual(s.lastSummary["user"], 1)
    }

    func testScrubbingTwiceIsStable() {
        let s = makeScrubber()
        let once = s.scrub("/Users/jdoe/src/acme/x jane@acme.io")
        XCTAssertEqual(s.scrub(once), once)
    }
}

final class ScrubberAllowListTests: XCTestCase {
    func testProjectNamesThatContainToolNamesAreStillHidden() {
        let s = Scrubber(home: "/Users/jdoe", userName: "jdoe", hostNames: [])
        XCTAssertEqual(s.scrub("/Users/jdoe/src/climate-app"), "/Users/USER/src/dir-1")
    }

    func testLearnIgnoresWellKnownNames() {
        let s = Scrubber(home: "/Users/jdoe", userName: "jdoe", hostNames: [])
        s.learn("node_modules", as: "dir")
        s.learn("build", as: "dir")
        XCTAssertEqual(s.scrub("node_modules build"), "node_modules build")
    }
}

final class ScrubberRegressionTests: XCTestCase {
    /// Regression: when the account's full name contains the username, the name redaction used to
    /// rewrite /Users/<name> before home paths were scrubbed, so folder names leaked.
    func testHomePathsAreScrubbedEvenWhenTheFullNameContainsTheUsername() {
        let s = Scrubber(home: "/Users/jane", userName: "jane", hostNames: [])
        s.redactName(["Jane", "Doe"])
        XCTAssertEqual(s.scrub("/Users/jane/Documents/acme-secret/x.txt"), "/Users/USER/Documents/dir-1/dir-2")
    }

    func testNamePrefixesAreHidden() {
        let s = Scrubber(home: "/Users/jane", userName: "jane", hostNames: [])
        s.redactName(["Jane"])
        XCTAssertEqual(s.scrub("Janes-MBP and Jane's laptop"), "redacted-1-MBP and redacted-1 laptop")
    }

    func testOldHostNamesInDotfilesAreHidden() {
        let s = Scrubber(home: "/Users/jane", userName: "jane", hostNames: ["Mac"])
        XCTAssertEqual(s.scrub("/Users/jane/.zcompdump-Janes-MBP-5.9.zwc"), "/Users/USER/dir-1")
    }

    func testStandardVolumeNamesAreNotLearned() {
        let s = Scrubber(home: "/Users/jane", userName: "jane", hostNames: [])
        for name in ["Preboot", "Recovery", "Update", "Macintosh HD - Data"] { s.learn(name, as: "volume") }
        s.learn("Acme Backups", as: "volume")
        XCTAssertEqual(s.scrub("Preboot Recovery Update Macintosh HD - Data Acme Backups"),
                       "Preboot Recovery Update Macintosh HD - Data volume-1")
    }

    func testPerUserTempFolderIsHidden() {
        let s = Scrubber(home: "/Users/jane", userName: "jane", hostNames: [])
        XCTAssertEqual(s.scrub("/var/folders/cb/cz_abc123/T/x"), "/var/folders/XX/XXXX/T/x")
    }
}

final class DiagnosticRedactionTests: XCTestCase {
    func testCommasSeparateExtraWordsEvenWhenGroupedWithAdjacentScalars() throws {
        let text = "macOS 15.2.0\n782153\nabc"
        for middle in ["xyz", "\u{200D}abc", "\u{0301}abc", "abc\u{0600}"] {
            let words = "782153,\(middle),15.2.0"
            let result = try XCTUnwrap(Scrubber.hideExtraWords(words, in: text))
            XCTAssertEqual(result.text, "macOS *\n*\nabc", middle.debugDescription)
            XCTAssertEqual(result.count, 2)
        }
    }

    func testUnicodeCaseExpansionHidesTheFullMatchInEitherOrder() throws {
        for words in ["Acces,Acceß", "Acceß,Acces"] {
            let result = try XCTUnwrap(Scrubber.hideExtraWords(words, in: "Full Disk Access on"))
            XCTAssertEqual(result.text, "Full Disk * on")
            XCTAssertEqual(result.count, 1)
        }
        for words in ["STRASS,Straße", "Straße,STRASS"] {
            let result = try XCTUnwrap(Scrubber.hideExtraWords(words, in: "STRASSE Straße"))
            XCTAssertEqual(result.text, "* *")
            XCTAssertEqual(result.count, 2)
        }
    }

    func testOverlapsHideTheEntireUnionWithoutEditingMasks() throws {
        let result = try XCTUnwrap(Scrubber.hideExtraWords(" acme, ACME-api, api-team, aa, xx, ,acme ", in: "Acme-API-Team aaaa XX"))
        XCTAssertEqual(result.text, "* * *")
        XCTAssertEqual(result.count, 3)
    }

    func testLongWordListIncludesLateMatchesAndOverlappingPrefixes() throws {
        let words = (0..<10_000).map { "package-\($0)" }.joined(separator: ",")
        let result = try XCTUnwrap(Scrubber.hideExtraWords(words + ",999-tail", in: "Package-9999 package-9999-tail"))
        XCTAssertEqual(result.text, "* *")
        XCTAssertEqual(result.count, 2)
    }

    func testShortNamesUnicodeAndPunctuationAreLiterals() throws {
        let result = try XCTUnwrap(Scrubber.hideExtraWords("李,é,a.b,[test],Q,🙂,秘密 公司", in: "李 E\u{301} a.b axb [test] qq 🙂 秘密 公司"))
        XCTAssertEqual(result.text, "* * * axb * ** * *")
        XCTAssertEqual(result.count, 8)
    }

    func testEmptyEditsLeaveUTF8Untouched() throws {
        let value = "a\u{301}b · abc"
        let result = try XCTUnwrap(Scrubber.hideExtraWords(" , , \n", in: value))
        XCTAssertTrue(result.text.utf8.elementsEqual(value.utf8))
        XCTAssertEqual(result.count, 0)
    }
}

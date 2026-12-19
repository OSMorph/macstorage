import Foundation

/// Parsers for tool output. Each takes the raw text a tool printed and returns plain values,
/// so they can be tested against captured output without running the tools.
public enum Parse {
    /// Docker's human sizes: "8.252GB", "112.8MB", "432kB", "0B", "7.49GB (90%)".
    public static func dockerSize(_ text: String) -> Int64? {
        let s = text.split(separator: " ").first.map(String.init) ?? text
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (suffix, factor) in units where s.hasSuffix(suffix) {
            guard let value = Double(s.dropLast(suffix.count)) else { return nil }
            return Int64((value * factor).rounded())
        }
        return nil
    }

    /// A JSON array of objects (`--format json`), with string, number and boolean values
    /// as strings ("true"/"false" for booleans); nil when it isn't one.
    public static func jsonArray(_ text: String) -> [[String: String]]? {
        (try? JSONDecoder().decode([[String: Scalar]].self, from: Data(text.utf8)))?.map { $0.compactMapValues(\.text) }
    }

    /// A JSON value kept as text when it's a string, number or boolean.
    private struct Scalar: Decodable {
        var text: String?

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { text = b ? "true" : "false" }
            else if let i = try? c.decode(Int64.self) { text = String(i) }
            else if let d = try? c.decode(Double.self) { text = String(d) }
            else { text = try? c.decode(String.self) }
        }
    }

    /// One JSON object per line, as printed by `--format '{{json .}}'`. Lines that aren't
    /// valid JSON objects are ignored.
    public static func jsonLines(_ text: String) -> [[String: String]] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return object.compactMapValues { value in
                switch value {
                case let s as String: s
                case let n as NSNumber: n.stringValue
                default: nil
                }
            }
        }
    }

    public struct DockerUsage: Equatable, Sendable {
        public var type: String
        public var total: Int
        public var active: Int
        public var size: Int64
        public var reclaimable: Int64
    }

    /// `docker system df --format '{{json .}}'`
    public static func dockerSystemDF(_ text: String) -> [DockerUsage] {
        jsonLines(text).compactMap { row in
            // Podman prints exact byte counts too (RawSize); Docker only rounded text.
            guard let type = row["Type"], let size = row["RawSize"].flatMap({ Int64($0) }) ?? row["Size"].flatMap(dockerSize) else { return nil }
            return DockerUsage(type: type, total: Int(row["TotalCount"] ?? "") ?? 0, active: Int(row["Active"] ?? "") ?? 0,
                               size: size, reclaimable: row["RawReclaimable"].flatMap({ Int64($0) }) ?? row["Reclaimable"].flatMap(dockerSize) ?? 0)
        }
    }

    public struct BuildRecord: Equatable, Sendable {
        public var id: String
        public var bytes: Int64?
        public var reclaimable: Bool
    }

    /// `docker buildx du --verbose`: blank-line-separated records of "Key: value" lines.
    /// Records in use show `Reclaimable: false`.
    public static func buildxRecords(_ text: String) -> [BuildRecord] {
        text.components(separatedBy: "\n\n").compactMap { block in
            var fields: [String: String] = [:]
            for line in block.split(separator: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                fields[line[..<colon].trimmingCharacters(in: .whitespaces)] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard let id = fields["ID"], !id.isEmpty else { return nil }
            return BuildRecord(id: id, bytes: fields["Size"].flatMap(dockerSize), reclaimable: fields["Reclaimable"] == "true")
        }
    }

    /// Non-empty lines that look like absolute paths (tools that print one path per line).
    public static func paths(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("/") }
    }

    /// `nix-store -q --size <paths…>` prints one byte count per line.
    public static func nixSizes(_ text: String) -> Int64 {
        text.split(whereSeparator: \.isNewline).compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) }.reduce(0, +)
    }

    public struct BrewCleanup: Equatable, Sendable {
        public var targets: [Target]
        public var total: Int64?
        /// Lines that announce anything other than a listed removal (pruned links,
        /// autoremoved formulae). When there are any, the list isn't the whole scope.
        public var unrecognized: [String] = []
    }

    /// `brew cleanup -n`: "Would remove: /path (N files, 33.6MB)" lines and a closing
    /// "This operation would free approximately 240.5MB of disk space."
    public static func brewCleanup(_ text: String) -> BrewCleanup {
        var targets: [Target] = [], unrecognized: [String] = []
        var total: Int64?
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("Would remove: ") {
                // "<path> (<details>)": paths may contain " (", so split at the last one.
                let rest = String(line.dropFirst("Would remove: ".count))
                let open = rest.range(of: " (", options: .backwards)
                let path = open.map { String(rest[..<$0.lowerBound]) } ?? rest
                let details = open.map { rest[$0.upperBound...] } ?? ""
                let size = details.split(separator: ",").last.flatMap { dockerSize($0.trimmingCharacters(in: CharacterSet(charactersIn: " )"))) }
                targets.append(Target(path, bytes: size))
            } else if let r = line.range(of: "free approximately ") {
                total = dockerSize(line[r.upperBound...].components(separatedBy: " ").first ?? "")
            } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                unrecognized.append(line)
            }
        }
        return BrewCleanup(targets: targets, total: total, unrecognized: unrecognized)
    }
}

/// Direct references from one on-demand Nix listing. These are never cleanup targets.
public struct NixRoots: Equatable, Sendable {
    public enum Status: Sendable { case complete, partial, empty, unavailable }

    public enum Kind: String, Sendable {
        case systemGeneration = "System generation"
        case profileGeneration = "Profile generation"
        case resultLink = "Result link"
        case transient = "Transient root"
        case other = "Other"
    }

    public struct Root: Identifiable, Equatable, Sendable {
        // String equality would merge canonically equivalent filesystem spellings.
        public let id: [UInt8]
        public let link: String
        public let kind: Kind
    }

    public struct Group: Identifiable, Equatable, Sendable {
        public var id: String { target }
        public let target: String
        public var title: String { String(target.drop(while: { $0 != "-" }).dropFirst()) }
        public let roots: [Root]
        public var directReferences: Int { roots.count }
    }

    public let status: Status
    public let groups: [Group]
    public static let unavailable = NixRoots(status: .unavailable, groups: [])

    /// Keep every holder of a matching target so the reference count stays in context.
    public func filtered(_ query: String) -> [Group] {
        guard !query.isEmpty else { return groups }
        return groups.filter { group in
            group.target.localizedCaseInsensitiveContains(query)
                || group.roots.contains { $0.link.localizedCaseInsensitiveContains(query) }
        }
    }

    // Shortest link and separator are "/x -> ". Allow room for deeply nested, escaped paths.
    static let lineBytes = (6 + Scrubber.NixAliases.pathBytes.lowerBound)...(16 * 1_024)

    // std::filesystem can print literal LFs inside a quoted link. Keep the span through
    // the unescaped closing quote (or EOF) together so parseLine rejects it as a whole.
    static func nextRow(in rest: inout Substring.UTF8View, quotedLinks: Bool) -> Substring.UTF8View? {
        guard !rest.isEmpty else { return nil }
        var tail = rest
        if quotedLinks, tail.first == UInt8(ascii: "\"") {
            tail = tail.dropFirst()
            while let byte = tail.popFirst() {
                if byte == UInt8(ascii: "\"") { break }
                if byte == UInt8(ascii: "\\") { _ = tail.popFirst() }
            }
        }
        let end = tail.firstIndex(of: 10) ?? tail.endIndex
        let row = rest[..<end]
        rest = tail[end...].dropFirst()
        return row
    }

    /// Call only on successful, untruncated output. A visibility warning rules out a clean empty result.
    public static func parse(_ output: String, home: String, incomplete: Bool = false) -> NixRoots {
        var links: [String: Set<[UInt8]>] = [:]
        var partial = incomplete
        var rest = output.utf8[...]
        while let row = nextRow(in: &rest, quotedLinks: true) {
            guard lineBytes.contains(row.count), let pair = parseLine(String(decoding: row, as: UTF8.self)) else {
                if !row.allSatisfy({ $0 == 32 }) { partial = true }
                continue
            }
            links[pair.target, default: []].insert(Array(pair.link.utf8))
        }
        guard !links.isEmpty else { return partial ? .unavailable : NixRoots(status: .empty, groups: []) }

        let directory = Array(homePrefix(home).utf8.dropLast())
        func inHome(_ path: [UInt8]) -> Bool {
            path.starts(with: directory) && (path.count == directory.count || path[directory.count] == UInt8(ascii: "/"))
        }
        let groups = links.map { target, holders in
            let roots = holders.sorted { a, b in
                let aHome = inHome(a), bHome = inHome(b)
                return aHome == bHome ? a.lexicographicallyPrecedes(b) : aHome
            }.map { bytes in
                let link = String(decoding: bytes, as: UTF8.self)
                return Root(id: bytes, link: link, kind: kind(of: link, home: home))
            }
            return Group(target: target, roots: roots)
        }.sorted { $0.target < $1.target }
        return NixRoots(status: partial ? .partial : .complete, groups: groups)
    }

    /// Parse exactly one physical line. A second separator would invalidate the store path.
    public static func parseLine(_ line: String) -> (link: String, target: String)? {
        let scalars = line.unicodeScalars
        guard lineBytes.contains(line.utf8.count), let separator = scalars.firstRange(of: " -> ".unicodeScalars) else { return nil }
        let target = String(scalars[separator.upperBound...])
        guard Scrubber.NixAliases.components(target) != nil else { return nil }
        let field = scalars[..<separator.lowerBound]
        let link: String
        if field.first == "\"" {
            guard field.count >= 2, field.last == "\"" else { return nil }
            var decoded = String.UnicodeScalarView()
            var input = field.dropFirst().dropLast().makeIterator()
            while let scalar = input.next() {
                if scalar == "\\" {
                    guard let escaped = input.next(), escaped == "\"" || escaped == "\\" else { return nil }
                    decoded.append(escaped)
                } else {
                    guard scalar != "\"" else { return nil }
                    decoded.append(scalar)
                }
            }
            link = String(decoded)
        } else {
            guard field.last != " ", !field.contains("\""), !field.contains("\\") else { return nil }
            link = String(field)
        }
        guard transient(link) || absoluteLink(link) else { return nil }
        return (link, target)
    }

    private static func absoluteLink(_ link: String) -> Bool {
        let path = link.unicodeScalars
        guard path.first == "/", !path.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) || $0 == "\u{fffd}"
        }) else { return false }
        return path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".unicodeScalars) && !$0.elementsEqual("..".unicodeScalars)
        }
    }

    private static func transient(_ link: String) -> Bool {
        link.hasPrefix("{temp:") && link.wholeMatch(of: /\{temp:[1-9][0-9]*\}/) != nil
    }

    private static func homePrefix(_ home: String) -> String {
        home.isEmpty || home.hasSuffix("/") ? home : home + "/"
    }

    public static func kind(of link: String, home: String) -> Kind {
        if transient(link) { return .transient }
        guard link.hasPrefix("/") else { return .other }
        if link.hasSuffix("/result") { return .resultLink }
        guard link.hasSuffix("-link") else { return .other }
        if link.wholeMatch(of: #//nix/var/nix/profiles/system-[1-9][0-9]*-link/#) != nil { return .systemGeneration }
        // A combining mark can share a Character with the preceding slash.
        let profile = #//nix/var/nix/profiles/(?:default|per-user/[^/]+/profile)-[1-9][0-9]*-link/#
        if link.wholeMatch(of: profile.matchingSemantics(.unicodeScalar)) != nil { return .profileGeneration }
        let prefix = (homePrefix(home) + ".local/state/nix/profiles/").utf8
        if link.utf8.starts(with: prefix) {
            let suffix = String(decoding: link.utf8.dropFirst(prefix.count), as: UTF8.self)
            if suffix.wholeMatch(of: /profile-[1-9][0-9]*-link/.matchingSemantics(.unicodeScalar)) != nil { return .profileGeneration }
        }
        return .other
    }
}

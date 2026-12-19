import Foundation

/// A scan check after capture. Only the recorder sees the original tool, arguments and output.
public struct ToolCall: Sendable {
    public enum Status: Sendable, Equatable {
        case exit(Int32), installed, missing, failed, cancelled

        fileprivate var label: String {
            switch self {
            case .exit(let code): "exit \(code)"
            case .installed: "installed"
            case .missing: "not installed"
            case .failed: "failed"
            case .cancelled: "cancelled"
            }
        }
    }

    public let operation: String
    public let argumentCount: Int
    public let status: Status
    public let elapsed: Duration
    public let timedOut: Bool
    public let truncated: Bool
    fileprivate var sample = ""
    fileprivate var omittedRows = 0
    fileprivate var capped = false

    fileprivate var heading: String {
        let time = elapsed.components
        let millis = String(format: "%03lld", time.attoseconds / 1_000_000_000_000_000)
        let args = argumentCount == 1 ? "1 argument" : "\(argumentCount) arguments"
        var line = "\n\(operation) · \(args) · \(status.label) · \(time.seconds).\(millis) s"
        if timedOut { line += " · timed out" }
        if truncated { line += " · truncated" }
        if omittedRows > 0 {
            line += "\nOutput omitted (\(omittedRows) \(omittedRows == 1 ? "row" : "rows"))"
            if capped { line += " · sample limit reached" }
        }
        return line + "\n"
    }

    /// Labels are constants, even for a recognized tool. Contexts, connections and checkout
    /// paths occupy argument slots, so never assemble a label from a command prefix.
    fileprivate static func label(_ tool: String, _ arguments: [String]) -> String {
        switch tool {
        case "nix-store": return "Nix store"
        case "brew": return arguments.isEmpty ? "Homebrew" : "Homebrew cleanup preview"
        case "xcrun": return arguments.isEmpty ? "Xcode tools" : "Unavailable simulators"
        case "go":
            if arguments == ["env", "GOMODCACHE"] { return "Go module cache" }
            return arguments == ["env", "GOCACHE"] ? "Go build cache" : "Go"
        case "npm": return arguments.isEmpty ? "npm" : "npm cache"
        case "pnpm": return arguments.isEmpty ? "pnpm" : "pnpm store"
        case "uv": return arguments.isEmpty ? "uv" : "uv cache"
        case "pip3": return arguments.isEmpty ? "pip" : "pip cache"
        case "git":
            switch arguments.dropFirst(2).first {
            case "status": return "Git status"
            case "check-ignore": return "Git ignored files"
            case "ls-files": return "Git tracked files"
            default: return "Git"
            }
        case "docker", "podman":
            let engine = tool == "docker" ? "Docker" : "Podman"
            let scoped = arguments.first == "--context" || arguments.first == "--connection"
            switch arguments.dropFirst(scoped ? 2 : 0).first {
            case "context": return engine + " contexts"
            case "machine": return engine + " machines"
            case "system": return engine + (scoped ? " disk usage" : " connections")
            case "info": return engine + " info"
            case "version": return engine + " version"
            case "images": return engine + " images"
            case "ps": return engine + " containers"
            case "volume": return engine + " volumes"
            case "buildx": return engine + " build cache"
            default: return engine
            }
        default: return "Other check"
        }
    }
}

public enum Diagnostics {
    public struct Report: Sendable {
        public let text: String
        public let replacementCount: Int
        public let omissionCount: Int
    }

    /// One scan. The Mac recorder serializes mutations and freezes a copy for review.
    public struct Session: Sendable {
        public private(set) var calls: [ToolCall] = []
        public private(set) var omittedCalls = 0
        private var aliases = Scrubber.NixAliases()
        // One process-seeded key per retained path, in the order the size samples must follow.
        private var pendingPaths: ArraySlice<Int>? = []
        private var knownSizes: [Int: Int64] = [:]
        private var sizeTotal: Int64 = 0
        // Reserve the version, access and count summary even when the last check fills the report.
        private var remaining = 2 * 1_024 * 1_024 - 512
        fileprivate var replacements = 0

        public init() {}

        public mutating func record(_ tool: String, _ arguments: [String], status: ToolCall.Status,
                                    elapsed: Duration, timedOut: Bool = false, truncated: Bool = false,
                                    stdout: String = "") {
            let local = tool == "nix-store" && arguments.starts(with: Rules.nixStoreArguments)
            let operation = arguments.dropFirst(Rules.nixStoreArguments.count)
            let dead = local && operation == ["--gc", "--print-dead"]
            let roots = local && operation == ["--gc", "--print-roots"]
            let sizeQuery = local && operation.starts(with: ["-q", "--size"])
            let paths = operation.dropFirst(2)
            let sizes = sizeQuery && (1...1_000).contains(paths.count)
                && paths.allSatisfy { Scrubber.NixAliases.components($0) != nil }
            let label: String
            if dead { label = "Nix dead paths" }
            else if roots { label = "Nix roots" }
            else if sizes {
                let count = paths.count
                label = "Nix sizes in bytes (\(count) \(count == 1 ? "path" : "paths"))"
            } else { label = ToolCall.label(tool, arguments) }
            var call = ToolCall(operation: label, argumentCount: arguments.count, status: status,
                                elapsed: max(.zero, elapsed), timedOut: timedOut, truncated: truncated)
            // After a gap even a repeated path could be paired with the wrong occurrence.
            defer { if sizeQuery && call.sample.isEmpty { pendingPaths = nil } }
            // The optional omission line (including the largest count and cap marker) fits in 80 bytes.
            let limit = min(64 * 1_024, remaining - call.heading.utf8.count - 80)
            guard limit >= 0 else { omittedCalls += 1; return }

            if !stdout.isEmpty {
                let rows = stdout.utf8.count { $0 == 10 } + (stdout.utf8.last == 10 ? 0 : 1)
                call.omittedRows = rows
                if status == .exit(0), !timedOut, !truncated {
                    if dead || roots {
                        capturePaths(stdout, roots: roots, in: &call, limit: limit)
                    } else if sizes, rows == paths.count {
                        captureSizes(stdout, paths: paths, in: &call, limit: limit)
                    }
                }
            }
            remaining -= call.heading.utf8.count + call.sample.utf8.count
            calls.append(call)
        }

        private mutating func capturePaths(_ output: String, roots: Bool, in call: inout ToolCall, limit: Int) {
            // Avoid splitting a large stream into an array or retaining slices of its storage.
            let lengths = roots ? NixRoots.lineBytes : Scrubber.NixAliases.pathBytes
            var rest = output.utf8[...]
            while let row = NixRoots.nextRow(in: &rest, quotedLinks: roots) {
                guard lengths.contains(row.count) else { continue }
                let line = String(decoding: row, as: UTF8.self)
                let space = limit - call.sample.utf8.count - 1
                let alias: String?
                if roots {
                    guard let pair = NixRoots.parseLine(line) else { continue }
                    alias = aliases.replaceRoot(pair, quoted: line.hasPrefix("\""), fitting: space)
                } else {
                    guard let parts = Scrubber.NixAliases.components(line) else { continue }
                    alias = aliases.replace(parts, fitting: space)
                }
                guard let alias else {
                    call.capped = true
                    break
                }
                if !roots { pendingPaths?.append(line.hashValue) }
                call.sample += alias + "\n"
                call.omittedRows -= 1
                replacements += roots ? 3 : 2 // store hash, package name and optional link
            }
        }

        /// A size batch is positional. A missing or invalid row would shift every subsequent match.
        private mutating func captureSizes(_ output: String, paths: ArraySlice<String>, in call: inout ToolCall, limit: Int) {
            guard output.utf8.count <= paths.count * 20,
                  let keys = pendingPaths?.prefix(paths.count),
                  keys.elementsEqual(paths.lazy.map(\.hashValue)) else { return }
            let lines = output.split(separator: "\n")
            guard lines.count == paths.count else { return }
            var batch: [Int: Int64] = [:]
            var sample = ""
            var total = sizeTotal
            for (key, line) in zip(keys, lines) {
                guard let size = Int64(line), size >= 0, String(size) == line,
                      size <= Int64.max - total else { return }
                if let known = batch[key] ?? knownSizes[key], known != size { return }
                batch[key] = size
                total += size
                sample += "\(size)\n"
            }
            guard sample.utf8.count <= limit else { call.capped = true; return }
            pendingPaths?.removeFirst(paths.count)
            knownSizes.merge(batch) { known, _ in known }
            sizeTotal = total
            call.sample = sample
            call.omittedRows = 0
        }
    }

    /// This is the only export value. Every edit starts from the same frozen, safe input.
    public static func report(_ session: Session, appVersion: String, osVersion: OperatingSystemVersion,
                              fullDiskAccess: Bool, incomplete: Bool, extraWords: String = "") -> Report? {
        let os = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
        let omittedRows = session.calls.reduce(0) { $0 + $1.omittedRows }
        var text = "MacStorage \(version(appVersion)) · macOS \(version(os))\n"
        text += "Full Disk Access \(fullDiskAccess ? "on" : "off") · Scan \(incomplete ? "incomplete" : "complete")\n"
        text += "Checks shown \(session.calls.count) · Checks omitted \(session.omittedCalls) · Output rows omitted \(omittedRows)\n"
        for call in session.calls {
            text += call.heading
            text += call.sample
        }
        guard let edited = Scrubber.hideExtraWords(extraWords, in: text) else { return nil }
        return Report(text: edited.text, replacementCount: session.replacements + edited.count,
                      omissionCount: session.omittedCalls + omittedRows)
    }

    private static func version(_ value: String) -> String {
        if value == "0.0.0-dev" || value == "0.0.0-local" { return value }
        guard value.utf8.count <= 14 else { return "unknown" }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({
            (1...4).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return "unknown" }
        return parts.map(String.init).joined(separator: ".")
    }
}

import Foundation
import StorageCore

/// The Nix store: dead paths (exact list, sized by Nix), old system generations, and the rest.
public struct NixProvider: Provider {
    public let area = "Nix"

    public init() {}

    public enum RootsResult: Equatable, Sendable {
        case listing(NixRoots)
        case unsupportedLocalStore
    }

    /// One user request. Never retry without the local selector or the print operation.
    public static func roots(tools: any ToolRunning, home: String) async -> RootsResult {
        guard !Task.isCancelled,
              let out = try? await tools.run("nix-store", Rules.nixStoreArguments + ["--gc", "--print-roots"], timeout: .seconds(30)),
              !Task.isCancelled, !out.timedOut, !out.truncated else { return .listing(.unavailable) }
        guard out.succeeded else {
            // Only an explicit rejection of the selector establishes this failure.
            switch out.stderr.split(separator: "\n", maxSplits: 1).first {
            case "error: unrecognised flag '--store'", "error: unrecognized flag '--store'",
                 "error: unknown flag '--store'", "error: don't know how to open Nix store 'auto'":
                return .unsupportedLocalStore
            default:
                return .listing(.unavailable)
            }
        }
        let roots = NixRoots.parse(out.stdout, home: home, incomplete: out.stderr.contains { !$0.isWhitespace })
        return .listing(Task.isCancelled ? .unavailable : roots)
    }

    public func scan(_ ctx: ScanContext) async -> ProviderResult {
        guard ctx.exists("/nix/store") else {
            return ProviderResult(coverage: [CoverageEntry(area: area, status: .skipped, detail: "Nix isn't installed.")])
        }
        return await scanInstalled(ctx) {
            let generations = ((try? FileManager.default.contentsOfDirectory(atPath: "/nix/var/nix/profiles")) ?? [])
                .filter { $0.hasPrefix("system-") && $0.hasSuffix("-link") }.count
            // In a folder on the Data volume only the dead paths are measured.
            let ownVolume = SystemProvider.isMountPoint("/nix")
            return (generations, ownVolume, ownVolume ? SystemProvider.spaceUsed("/nix") : nil)
        }
    }

    func scanInstalled(_ ctx: ScanContext, storeInfo: () -> (generations: Int, ownVolume: Bool, volume: Int64?)) async -> ProviderResult {
        guard let dead = await ctx.output("nix-store", Rules.nixStoreArguments + ["--gc", "--print-dead"], timeout: .seconds(600)) else {
            let installed = ctx.tools.isInstalled("nix-store")
            let detail = installed ? "Couldn’t list dead paths in the local Nix store."
                                   : "Couldn’t check the local Nix store because nix-store wasn’t found."
            return ProviderResult(coverage: [CoverageEntry(area: area, status: installed ? .failed : .skipped, detail: detail)])
        }
        guard let paths = Self.deadPaths(dead) else {
            return ProviderResult(coverage: [CoverageEntry(area: area, status: .failed,
                detail: "Couldn’t verify the list of dead paths in the local Nix store.")])
        }
        var deadBytes: Int64 = 0, unsized = 0
        for start in stride(from: 0, to: paths.count, by: 1_000) {
            let batch = paths[start..<min(start + 1_000, paths.count)]
            if let sizes = await ctx.output("nix-store", Rules.nixStoreArguments + ["-q", "--size"] + batch, timeout: .seconds(120)),
               let total = Self.addSizes(sizes, count: batch.count, to: deadBytes) {
                deadBytes = total
            } else {
                unsized += batch.count
            }
        }
        // Paths Nix couldn't size make the dead total a lower bound, and the rest unknown.
        let sized = unsized == 0
        let (generations, ownVolume, volume) = storeInfo()
        let facts = [
            Fact(.nixDeadPaths, onDisk: sized ? .bytes(deadBytes) : .atLeast(deadBytes), targets: paths.map { Target($0) }, path: "/nix/store", counts: ["paths": paths.count]),
            Fact(.nixOldGenerations, onDisk: .notMeasured, reclaimable: .notMeasured, counts: ["generations": max(0, generations - 1)]),
            Fact(.nixLive, onDisk: sized ? volume.map { .bytes(max(0, $0 - deadBytes)) } ?? .notMeasured : .notMeasured),
        ]
        let count = plural(paths.count, "dead path")
        let detail: String
        if !sized {
            detail = "\(count) found in the local Nix store, but \(unsized) couldn’t be sized. The dead total is a lower bound."
        } else if !ownVolume {
            detail = "\(count) sized. The rest of the local Nix store wasn’t measured because /nix isn’t a separate volume."
        } else if volume == nil {
            detail = "\(count) sized. Couldn’t read the size of the local Nix volume, so the rest of the store wasn’t measured."
        } else {
            detail = "\(count) sized. Old generations weren’t measured."
        }
        let owner = Owner(id: "nix", name: "Nix store", kind: .developerTools, location: ownVolume ? "/nix (its own APFS volume)" : "/nix",
                          isOwnVolume: ownVolume, items: facts.map(Rules.item))
        return ProviderResult(owners: [owner], coverage: [CoverageEntry(area: area, status: sized && volume != nil ? .measured : .failed, detail: detail)])
    }

    /// Only empty output means no paths. Validate every LF-delimited row before sizing any batch.
    private static func deadPaths(_ output: String) -> [String]? {
        var paths: [String] = [], seen = Set<String>()
        var rest = output.utf8[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            let path = String(decoding: rest[..<end], as: UTF8.self)
            guard Scrubber.isNixStorePath(path), seen.insert(path).inserted else { return nil }
            paths.append(path)
            rest = rest[end...].dropFirst()
        }
        return paths
    }

    /// Accept a whole batch or none of it. Nix prints one unsigned decimal per path.
    private static func addSizes(_ output: String, count: Int, to previous: Int64) -> Int64? {
        guard output.utf8.count <= count * 20 else { return nil } // 19 digits and a newline
        var rows = output.split(separator: "\n", maxSplits: count, omittingEmptySubsequences: false)
        if rows.last?.isEmpty == true { rows.removeLast() }
        guard rows.count == count else { return nil }
        var total = previous
        for row in rows {
            guard let bytes = Int64(row), bytes >= 0, String(bytes) == row, bytes <= Int64.max - total else { return nil }
            total += bytes
        }
        return total
    }
}

/// Language toolchains' caches: Go, npm, pnpm, volta, uv, pip, Poetry, pyenv, Cargo,
/// rustup, Gradle, Maven.
public struct LanguageCachesProvider: Provider {
    public let area = "Language caches"

    public init() {}

    /// Scan and preflight ask the same tool for the folder its command clears.
    static func cacheQuery(_ kind: ItemKind) -> (String, [String])? {
        switch kind {
        case .goModuleCache: ("go", ["env", "GOMODCACHE"])
        case .goBuildCache: ("go", ["env", "GOCACHE"])
        case .npmCache: ("npm", ["config", "get", "cache"])
        case .uvCache: ("uv", ["cache", "dir"])
        case .pipCache: ("pip3", ["cache", "dir"])
        default: nil
        }
    }

    /// The part of a tool's cache folder its clean command empties, when not all of it:
    /// `npm cache clean` empties `_cacache` and leaves `_logs` and `_npx`.
    private static let clearedSubfolder: [ItemKind: String] = [.npmCache: "_cacache"]

    static func reportedRoot(_ kind: ItemKind, _ answer: String) -> String? {
        // LF and CRLF each form one Character. Spaces and tabs are part of the name.
        var path = answer
        if path.last == "\n" || path.last == "\r\n" { path.removeLast() }
        guard CacheFolder.validPath(path) else { return nil }
        return path + (clearedSubfolder[kind].map { "/" + $0 } ?? "")
    }

    private typealias MeasuredCache = (fact: Fact, identity: FileIdentity)
    private typealias CacheResult = (MeasuredCache?, CoverageEntry?)

    /// Returns the fact, or a coverage entry when the tool is installed but didn't answer.
    private func cache(_ ctx: ScanContext, _ kind: ItemKind) async -> CacheResult {
        guard let (tool, args) = kind == .pnpmStore ? ("pnpm", ["store", "path"]) : Self.cacheQuery(kind) else { return (nil, nil) }
        let area = kind == .pnpmStore ? "pnpm store" : "\(tool) cache"
        guard let answer = await ctx.output(tool, args) else {
            return (nil, ctx.tools.isInstalled(tool) ? ctx.unavailable(tool, area: area, what: tool) : nil)
        }
        guard let reported = Self.reportedRoot(kind, answer) else {
            return (nil, CoverageEntry(area: area, status: .failed, detail: "\(tool) didn't report a single cache folder, so its cache wasn't measured."))
        }
        return (await Self.cacheFact(kind, reported, ctx.walk()), nil)
    }

    private static func cacheFact(_ kind: ItemKind, _ reported: String, _ options: WalkOptions, refreshing item: Item? = nil) async -> MeasuredCache? {
        await offload {
            guard let folder = CacheFolder(reported, options) else { return nil }
            if let item {
                guard case .folder(let scanned)? = item.scopeGuard, folder.identity.isSameObject(as: scanned) else { return nil }
                if let resolved = item.resolvedPath, !resolved.utf8.elementsEqual(folder.resolved.utf8) { return nil }
            }
            if kind == .pnpmStore {
                // pnpm alone decides what to prune. Don't make a manifest or a cleanup guard.
                let size = FileSizes.measure(folder.resolved, options)
                guard folder.unchanged else { return nil }
                guard size.isComplete, size.skippedSubtrees == 0 else {
                    // Its identity can still rule out another cache claiming the same folder.
                    return (Fact(kind, onDisk: .atLeast(size.allocated), reclaimable: .unknown, path: reported), folder.identity)
                }
                return (Fact(kind, onDisk: size.onDisk, reclaimable: size.reclaimable, path: reported), folder.identity)
            }
            let (targets, size) = FileSizes.manifest(folder.resolved, options)
            guard folder.unchanged else { return nil }
            var fact = Fact(kind, onDisk: size.onDisk, sharedBytes: size.shared > 0 ? size.shared : nil, reclaimable: size.reclaimable,
                            targets: targets, root: reported, resolvedPath: folder.resolved)
            fact.targetsComplete = size.isComplete
            fact.scopeGuard = .folder(folder.identity)
            return (fact, folder.identity)
        }
    }

    /// A folder the app moves to the Trash as a whole, or one only the user handles.
    private func folder(_ ctx: ScanContext, _ kind: ItemKind, _ path: String) async -> MeasuredCache? {
        let p = ctx.expand(path), options = ctx.walk()
        return await offload {
            guard let folder = CacheFolder(p, options) else { return nil }
            // Compare resolved folders, but measure and approve the original Trash target.
            let size = FileSizes.measure(p, options)
            guard folder.unchanged, let target = FileSizes.identity(p) else { return nil }
            let fact = Fact(kind, onDisk: size.onDisk, sharedBytes: size.shared > 0 ? size.shared : nil, reclaimable: size.reclaimable,
                            targets: [Target(p, bytes: size.privateBytes, identity: target)], path: p)
            return (fact, folder.identity)
        }
    }

    public func scan(_ ctx: ScanContext) async -> ProviderResult {
        // Avoid keeping six async let buffers alive across the folder walks on Swift 6.1.
        let kinds: [ItemKind] = [.goModuleCache, .goBuildCache, .npmCache, .uvCache, .pipCache, .pnpmStore]
        let asked = await withTaskGroup(of: (Int, CacheResult).self) { group in
            for (index, kind) in kinds.enumerated() {
                group.addTask { (index, await self.cache(ctx, kind)) }
            }
            var results = [CacheResult](repeating: (nil, nil), count: kinds.count)
            for await (index, result) in group { results[index] = result }
            return results
        }
        var failures = asked.compactMap(\.1)
        let settings = ctx.tools.cacheSettings
        let cargo = settings["CARGO_HOME"] ?? "~/.cargo", rustup = settings["RUSTUP_HOME"] ?? "~/.rustup", gradle = settings["GRADLE_USER_HOME"] ?? "~/.gradle"
        let fixed = [
            await folder(ctx, .voltaToolchains, "~/.volta"),
            await folder(ctx, .poetryCache, "~/Library/Caches/pypoetry"),
            await folder(ctx, .pyenvVersions, "~/.pyenv/versions"),
            await folder(ctx, .cargoRegistry, cargo + "/registry"),
            await folder(ctx, .rustupToolchains, rustup + "/toolchains"),
            await folder(ctx, .gradleCaches, gradle + "/caches"),
            await folder(ctx, .mavenRepository, "~/.m2/repository"),
        ]
        // No single cache can claim a folder shared with another, even a fixed path.
        let reports = asked.compactMap(\.0) + fixed.compactMap { $0 }
        var unique: [ItemKind: Fact] = [:]
        for (fact, identity) in reports {
            if reports.contains(where: { $0.fact.kind != fact.kind && $0.identity.isSameObject(as: identity) }) { continue }
            unique[fact.kind] = fact
        }
        if unique.count < reports.count {
            failures.append(CoverageEntry(area: "Shared cache folders", status: .skipped,
                detail: "Multiple caches reported the same folder. Those caches were left out of totals and cleanup."))
        }
        if unique[.pnpmStore]?.onDisk.isExact == false {
            unique[.pnpmStore] = nil
            failures.append(CoverageEntry(area: "pnpm store", status: .skipped,
                detail: "The pnpm store couldn't be measured completely, so it was left out of totals."))
        }
        let groups: [(String, String, [ItemKind])] = [
            ("go", "Go", [.goModuleCache, .goBuildCache]),
            ("node", "Node.js", [.npmCache, .pnpmStore, .voltaToolchains]),
            ("python", "Python", [.uvCache, .pipCache, .poetryCache, .pyenvVersions]),
            ("rust", "Rust", [.cargoRegistry, .rustupToolchains]),
            ("jvm", "Java (Gradle, Maven)", [.gradleCaches, .mavenRepository]),
        ]
        let owners = groups.compactMap { id, name, kinds -> Owner? in
            let facts = kinds.compactMap { unique[$0] }
            guard !facts.isEmpty else { return nil }
            return Owner(id: id, name: name, kind: .developerTools,
                         location: facts.compactMap(\.path).map(ctx.display).joined(separator: ", "), items: facts.map(Rules.item))
        }
        let coverage = owners.isEmpty ? [] : [CoverageEntry(area: area, status: .measured, detail: owners.map(\.name).joined(separator: ", ") + ".")]
        return ProviderResult(owners: owners, coverage: coverage + failures)
    }
}

extension LanguageCachesProvider {
    /// Relist new cache contents after a skipped step. A different folder requires
    /// a full scan because another cache may already claim it.
    public static func refreshed(_ item: Item, _ ctx: ScanContext) async -> Item? {
        guard case .clearFolder(_, let root, .mac) = item.action, cacheQuery(item.kind) != nil,
              clearedSubfolder[item.kind].map({ root.hasSuffix("/" + $0) }) ?? true,
              let fact = await cacheFact(item.kind, root, ctx.walk(), refreshing: item)?.fact, fact.targetsComplete else { return nil }
        var fresh = Rules.item(fact)
        fresh.id = item.id
        return fresh
    }
}

/// Homebrew: what `brew cleanup` would remove, from its own dry run.
public struct HomebrewProvider: Provider {
    public let area = "Homebrew"

    public init() {}

    public func scan(_ ctx: ScanContext) async -> ProviderResult {
        guard let dryRun = await ctx.output("brew", ["cleanup", "-n"], timeout: .seconds(300)) else {
            return ProviderResult(coverage: [ctx.unavailable("brew", area: area, what: "Homebrew")])
        }
        let cleanup = Parse.brewCleanup(dryRun)
        let bytes = cleanup.total ?? cleanup.targets.compactMap(\.bytes).reduce(0, +)
        var fact = Fact(.homebrewOldVersions, onDisk: .bytes(bytes), targets: cleanup.targets.map { Target(ctx.display($0.id), bytes: $0.bytes) })
        // A dry run that announces more than removals (pruned links…) isn't a complete list.
        fact.targetsComplete = cleanup.unrecognized.isEmpty
        return ProviderResult(owners: bytes > 0 ? [Owner(id: "homebrew", name: "Homebrew", kind: .developerTools, location: "/opt/homebrew", items: [Rules.item(fact)])] : [],
                              coverage: [CoverageEntry(area: area, status: .measured, detail: "Dry run of brew cleanup.")])
    }
}

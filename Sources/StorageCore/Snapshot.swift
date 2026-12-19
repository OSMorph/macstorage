import Foundation

/// What one scan found. Every view reads from a snapshot, so they always agree.
public struct Snapshot: Codable, Equatable, Sendable {
    public var date: Date
    public var scanDuration: TimeInterval
    public var disk: DiskUsage
    public var owners: [Owner]
    public var coverage: [CoverageEntry]
    /// Folder sizes for the By folder view, keyed by path ("~", "~/Library").
    public var folders: [String: [FolderEntry]]
    /// How sizes were measured; nil for a scan saved by version 0.1.0 (see `migrated()`).
    public var format: Int? = Snapshot.currentFormat

    /// Version 2 measures each APFS volume's own used space (0.1.0 read the container's).
    public static let currentFormat = 2
    /// A 0.1.0 scan after `migrated()`: its volume sizes are marked not measured.
    public static let migratedFormat = 1
    /// The coverage area for disk capacity and the macOS volumes.
    public static let volumesArea = "Volumes"
    /// Owners 0.1.0 sized from a whole APFS volume, so with the container's used space.
    public static let legacyVolumeOwners: Set<String> = ["macos", "nix"]

    public init(date: Date, scanDuration: TimeInterval, disk: DiskUsage, owners: [Owner],
                coverage: [CoverageEntry], folders: [String: [FolderEntry]] = [:]) {
        self.date = date
        self.scanDuration = scanDuration
        self.disk = disk
        self.owners = owners
        self.coverage = coverage
        self.folders = folders
    }

    /// Space on the Data volume no owner accounts for, when both readings are usable.
    public var unattributed: Int64? {
        guard disk.isValid, let used = disk.dataVolumeUsed, used >= 0, used <= disk.used else { return nil }
        // Only the macOS volumes have independent readings. Nix stores NAR estimates and a derived remainder.
        let volumes = owners.lazy.filter { $0.isOwnVolume && $0.hostSizeUnknown != true }
            .flatMap(\.items).filter { $0.kind == .macOSVolume }.compactMap(\.onDisk.bytes)
        guard let other = volumes.byteTotal, other <= disk.used - used else { return nil }
        // Subtract each nonnegative contribution so even overlapping sizes cannot overflow.
        return owners.lazy.filter { !$0.isOwnVolume }.reduce(used) { max(0, $0 - $1.hostOnDisk) }
    }

    public func owner(_ id: String) -> Owner? { owners.first { $0.id == id } }

    /// Older scans stored guest sizes and could omit a disk if the remaining
    /// guest rows summed to zero. Keep these display corrections out of the save.
    package struct FolderDisplay {
        package fileprivate(set) var levels: [String: [FolderEntry]]
        fileprivate var changes: [String: (shares: [OwnerShare], incomplete: Bool)] = [:]
    }

    package var displayedFolders: FolderDisplay {
        var display = FolderDisplay(levels: folders)
        guard !folders.isEmpty else { return display }
        let byID = Dictionary(grouping: owners, by: \.id).compactMapValues { $0.count == 1 ? $0.first : nil }
        var disks: [String: [OwnerShare]] = [:]
        for owner in owners where owner.hostBytes != nil && owner.hostItems.isEmpty {
            guard byID[owner.id] != nil, let disk = owner.savedDiskPath,
                  let share = owner.folderShare(matching: { $0 != nil }) else { continue }
            for path in folders.keys where disk.hasPrefix(path + "/") {
                let child = disk.dropFirst(path.count + 1).prefix { $0 != "/" }
                disks[path + "/" + child, default: []].append(share)
            }
        }
        for (path, entries) in folders {
            for (i, entry) in entries.enumerated() {
                let full = path + "/" + entry.name
                let measured = disks[full]?.filter {
                    entry.bytes != nil && (entry.isFolder != false || byID[$0.ownerID]?.savedDiskPath == full)
                } ?? []
                guard !entry.owners.isEmpty || !measured.isEmpty else { continue }
                let replacements = Dictionary(uniqueKeysWithValues: measured.map { ($0.ownerID, $0) })
                var seen = Set<String>()
                var incomplete = false
                var shares: [OwnerShare] = []
                for share in entry.owners + measured where seen.insert(share.ownerID).inserted {
                    if let disk = replacements[share.ownerID] {
                        shares.append(disk)
                    } else if let owner = byID[share.ownerID], share.bytes >= 0,
                              owner.keepsFolderShare(at: full, legacy: disk.capacityMeasured == nil) {
                        shares.append(share)
                    } else {
                        incomplete = true
                    }
                }
                shares.sort { $0.bytes > $1.bytes }
                guard shares != entry.owners || !measured.isEmpty else { continue }
                display.levels[path]?[i].owners = shares
                display.levels[path]?[i].kind = shares.first.flatMap { byID[$0.ownerID]?.kind } ?? .personalFiles
                display.changes[full] = (shares, incomplete)
            }
        }
        return display
    }

    package func folderAttribution(_ entry: FolderEntry, in path: String, using display: FolderDisplay? = nil)
        -> (shares: [OwnerShare], total: Measure) {
        let shares: [OwnerShare], incomplete: Bool
        if folders[path] != nil {
            (shares, incomplete) = (display ?? displayedFolders).changes[path + "/" + entry.name] ?? (entry.owners, false)
        } else {
            // A level measured on demand already uses the nearest enclosing owner.
            shares = entry.owners.filter { $0.bytes >= 0 && owner($0.ownerID) != nil }
            incomplete = shares.count != entry.owners.count
        }
        guard let bytes = shares.lazy.map(\.bytes).byteTotal else { return (shares, .atLeast(.max)) }
        if !incomplete { return (shares, .bytes(bytes)) }
        return (shares, shares.isEmpty ? .notMeasured : .atLeast(bytes))
    }

    /// True for a scan that was stopped or is still running: some areas weren't measured.
    public var isPartial: Bool { coverage.contains { $0.status == .stopped } }

    /// Areas the scan didn't finish.
    public var unfinishedAreas: [String] { coverage.filter { $0.status == .stopped }.map(\.area) }

    /// A saved Nix command may predate local store selection even in format 2.
    /// Retire it without changing the store the user approved.
    public func migrated() -> Snapshot {
        var s = self
        for (o, owner) in owners.enumerated() {
            for (i, item) in owner.items.enumerated() where item.kind == .nixDeadPaths && !item.action.isLocalNixDelete {
                s.owners[o].items[i].action = .none
                s.owners[o].items[i].tier = .leaveAlone
                s.owners[o].items[i].explanation = Rules.nixRescanMessage
            }
        }
        // Version 0.1.0 read the whole APFS container's usage for each volume.
        guard format == nil else { return s }
        s.format = Self.migratedFormat
        s.disk.dataVolumeUsed = nil
        for o in s.owners.indices {
            for i in s.owners[o].items.indices where [.macOSVolume, .nixLive].contains(s.owners[o].items[i].kind) {
                s.owners[o].items[i].onDisk = .notMeasured
            }
        }
        let note = "Saved by version 0.1.0, which misread the macOS, Nix and Data volumes' sizes. Scan again to measure them."
        s.coverage.removeAll { $0.area == Self.volumesArea }
        s.coverage.append(CoverageEntry(area: Self.volumesArea, status: .notMeasured, detail: note))
        for c in s.coverage.indices where s.coverage[c].area == "Nix" && s.coverage[c].status == .measured {
            s.coverage[c].status = .failed
            s.coverage[c].detail = "Saved by version 0.1.0, which misread the /nix volume's size; the dead paths Nix sized itself stand. Scan again to measure the rest."
        }
        s.coverage.sort { $0.area < $1.area }
        return s
    }
}

private extension Owner {
    func keepsFolderShare(at path: String, legacy: Bool) -> Bool {
        let count = hostItems.count
        if count == items.count { return true }
        // A pre-R5 mixed share has no per-path breakdown.
        if count > 0 { return !legacy }
        // A child measured inside the image directory keeps its own allocation.
        return savedDiskPath.map { path.hasPrefix($0 + "/") } == true
    }

    /// Docker records the image directory, Podman the file inside it. Match
    /// the saved location against that path without consulting today's home.
    var savedDiskPath: String? {
        guard location.hasPrefix("~/"), let path = items.first?.path,
              items.allSatisfy({ $0.path == path }), path.hasPrefix("/") || path.hasPrefix("~/"),
              path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        if path.hasPrefix("~/") { return path == location || path.hasPrefix(location + "/") ? path : nil }
        let suffix = location.dropFirst()
        if path.count > suffix.count, path.hasSuffix(suffix) { return location }
        guard let slash = path.lastIndex(of: "/"), path[..<slash].count > suffix.count,
              path[..<slash].hasSuffix(suffix) else { return nil }
        return location + path[slash...]
    }
}

public struct DiskUsage: Codable, Equatable, Sendable {
    public var total: Int64
    public var free: Int64
    /// Whether both values were reported. Older scans stored zero for a failed read.
    public private(set) var capacityMeasured: Bool?
    /// Space macOS can free on its own when needed (caches it manages, purgeable snapshots).
    public var purgeable: Int64
    /// Used space on the Data volume (where the user's files and caches live), or nil when
    /// it couldn't be measured.
    public var dataVolumeUsed: Int64?

    public init(total: Int64?, free: Int64?, purgeable: Int64, dataVolumeUsed: Int64?) {
        capacityMeasured = total != nil && free != nil
        self.total = total ?? 0
        self.free = free ?? 0
        self.purgeable = purgeable
        self.dataVolumeUsed = dataVolumeUsed
    }

    public var isValid: Bool {
        total > 0 && free >= 0 && free <= total && (capacityMeasured ?? (free > 0))
    }

    /// Only meaningful when `isValid`. Keep the nonoptional byte count for saved summaries.
    public var used: Int64 { isValid ? total - free : 0 }
}

/// One line of the Scan coverage view: what was measured, skipped or denied, and why.
public struct CoverageEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case measured, skipped, noAccess, notMeasured
        /// The scan was stopped (or is still running) before this area finished.
        case stopped
        /// The tool is installed but its listing failed, so nothing was measured.
        case failed
    }

    public var area: String
    public var status: Status
    public var detail: String
    public var seconds: TimeInterval?

    public var id: String { area }

    public init(area: String, status: Status, detail: String, seconds: TimeInterval? = nil) {
        self.area = area
        self.status = status
        self.detail = detail
        self.seconds = seconds
    }
}

public struct FolderEntry: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    /// nil when the folder couldn't be read (no Full Disk Access) or wasn't scanned.
    public var bytes: Int64?
    public var kind: OwnerKind
    /// True when some folders inside couldn't be read, so `bytes` is a lower bound.
    public var isPartial: Bool
    /// Owners holding space in this folder and how much, largest first.
    public var owners: [OwnerShare]
    /// True for a folder, false for a file; nil in scans saved before 0.1.2.
    public var isFolder: Bool?

    public var id: String { name }

    public init(name: String, bytes: Int64?, kind: OwnerKind, isPartial: Bool = false,
                owners: [OwnerShare] = [], isFolder: Bool? = nil) {
        self.name = name
        self.bytes = bytes
        self.kind = kind
        self.isPartial = isPartial
        self.owners = owners
        self.isFolder = isFolder
    }
}

public struct OwnerShare: Codable, Equatable, Sendable {
    public var ownerID: String
    public var bytes: Int64

    public init(ownerID: String, bytes: Int64) {
        self.ownerID = ownerID
        self.bytes = bytes
    }
}

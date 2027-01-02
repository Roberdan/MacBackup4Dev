import Foundation

/// The space the backups may use (4.6), like a surveillance recorder: beyond the limit the
/// oldest snapshots go, never the newest days. Snapshots share unchanged files (hard links),
/// so deleting the oldest frees only what was its own: the limit is checked again after every
/// deletion (`CleanupJob.State.stopBelowBytes`), never computed in advance.
enum SpaceBudget {
    struct Usage: Equatable {
        /// Space the backups take: the encrypted store's volume holds nothing else.
        var used: UInt64
        /// Most the volume can hold (the disk, or the NAS quota).
        var capacity: UInt64
    }

    /// What the history costs, from the snapshots' own manifests (no walk of millions of files).
    struct Estimate: Equatable {
        /// About one full copy of the data, without history.
        var baseline: UInt64
        /// New data per day, averaged over the recent days.
        var dailyGrowth: UInt64
        /// Days of history kept today.
        var historyDays: Int

        /// Days of history that fit in `limit` (nil when growth is unknown).
        func days(fitting limit: UInt64) -> Int? {
            guard dailyGrowth > 0 else { return nil }
            guard limit > baseline else { return 0 }
            return Int((limit - baseline) / dailyGrowth)
        }

        /// The smallest limit that still keeps `days` of history.
        func limit(keeping days: Int) -> UInt64 { baseline + UInt64(max(0, days)) * dailyGrowth }
    }

    /// The app shows sizes in units of 1024³ labelled "GB" (`Fmt.formatBytes`): the limit uses the same.
    static let gigabyte: UInt64 = 1_073_741_824
    /// Deleting stops 10% under the limit, so it does not start again after the next backup.
    static func target(for limit: UInt64) -> UInt64 { limit / 10 * 9 }

    /// `disk`: the physical disk or NAS share holding the backups (`Config.diskURL`): its size
    /// is what the limit is measured against. `used` is what the backups' own volume holds.
    static func usage(at destination: URL, disk: URL? = nil) -> Usage? {
        guard let used = volumeSpaceUsed(destination.path) else { return nil }
        var info = statfs()
        let capacityPath = disk.map { BackupEngine.isVolumeReallyMounted($0.path) ? $0.path : destination.path } ?? destination.path
        guard statfs(capacityPath, &info) == 0 else { return nil }
        return Usage(used: used, capacity: UInt64(info.f_blocks) * UInt64(info.f_bsize))
    }

    /// The volume's own used space, as `df` and the Finder report it. In an encrypted image
    /// "size minus free" is wrong: the free space is the backing disk's (measured 2026-11-30:
    /// 1,437 GB by subtraction, 923 GB really used).
    static func volumeSpaceUsed(_ path: String) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SPACEUSED)
        // The reply is packed: a 32-bit length, then the 64-bit value right after it.
        var buffer = [UInt8](repeating: 0, count: 64)
        let status = buffer.withUnsafeMutableBytes { getattrlist(path, &request, $0.baseAddress, $0.count, 0) }
        guard status == 0 else { return nil }
        let used = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
        return used >= 0 ? UInt64(used) : nil
    }

    /// `copied` = bytes each snapshot added (its manifest's `bytesCopied`), newest first.
    static func estimate(used: UInt64, snapshots: [(timestamp: Date, copied: UInt64)], now: Date = Date()) -> Estimate {
        guard let oldest = snapshots.last?.timestamp else { return Estimate(baseline: used, dailyGrowth: 0, historyDays: 0) }
        let history = max(0, Int(now.timeIntervalSince(oldest) / 86_400))
        // Everything added after the oldest snapshot is history; what is left is one full copy.
        let added = snapshots.dropLast().reduce(UInt64(0)) { $0 + $1.copied }
        let baseline = used > added ? used - added : used / 2
        // Growth: the last 14 days (or the history, if shorter), one day at least.
        let window = now.addingTimeInterval(-14 * 86_400)
        let recent = snapshots.filter { $0.timestamp >= window && $0.timestamp > oldest }
        let span = max(1, min(14, now.timeIntervalSince(max(window, oldest)) / 86_400))
        let growth = UInt64(Double(recent.reduce(UInt64(0)) { $0 + $1.copied }) / span)
        return Estimate(baseline: baseline, dailyGrowth: growth, historyDays: history)
    }

    static func estimate(destination: URL, now: Date = Date()) -> Estimate? {
        guard let usage = usage(at: destination) else { return nil }
        let snapshots = SnapshotCatalog.list(at: destination).map { info in
            (timestamp: info.timestamp, copied: added(by: info.manifest))
        }
        return estimate(used: usage.used, snapshots: snapshots, now: now)
    }

    /// What one snapshot added: copied files plus its database copies, which are written anew
    /// each time (a hard-linked, reused PostgreSQL dump adds nothing) and are not in `bytesCopied` (measured 2026-11-30: 1.5 GB of files, 12.9 GB of
    /// databases in one backup). Compressed copies count for the space they really take.
    static func added(by manifest: SnapshotManifest?) -> UInt64 {
        guard let manifest else { return 0 }
        let saved = min(manifest.compression?.savedBytes ?? 0, manifest.bytesCopied)
        return manifest.bytesCopied - saved + manifest.databases.filter { $0.file != nil && $0.reused != true }.reduce(0) { $0 + $1.bytes }
    }

    static func appliesTo(_ config: Config) -> Bool { config.encryption.setup != nil }

    /// Snapshots that may go to respect the limit, oldest first: never the newest, never the
    /// protected ones (the 3 newest complete, referenced apps), never the last `minDays` days.
    static func candidates(at destination: URL, minDays: UInt32, now: Date = Date()) -> [String] {
        guard let backups = try? RetentionManager.readBackups(at: destination) else { return [] }
        let protected = RetentionManager.protectedNames(backups, fillWithUnverified: false)
        let cutoff = now.addingTimeInterval(-Double(minDays) * 86_400)
        return backups.dropFirst().filter { $0.timestamp < cutoff && !protected.contains($0.name) }
            .sorted { $0.timestamp < $1.timestamp }.map(\.name)
    }

    /// The plan when the backups exceed `config`'s limit, or nil when nothing is to do.
    static func overLimitPlan(config: Config, now: Date = Date()) -> CleanupJob.State? {
        let limit = UInt64(config.retention.maxGB) * gigabyte
        let destination = URL(fileURLWithPath: config.destination.path)
        // Only an encrypted store's volume holds the backups alone: on a plain disk the used
        // space includes everything else on it, and deleting history would not bring it down.
        guard limit > 0, appliesTo(config), let usage = usage(at: destination, disk: config.diskURL), usage.used > limit else { return nil }
        let names = candidates(at: destination, minDays: config.retention.minDays, now: now)
        guard !names.isEmpty else { return nil }
        var plan = CleanupJob.plan(destination: destination,
                                   cutoff: now.addingTimeInterval(-Double(config.retention.minDays) * 86_400),
                                   names: names, now: now)
        plan.stopBelowBytes = target(for: limit)
        return plan
    }
}

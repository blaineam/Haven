import Foundation

/// Which stale message snapshots deserve an eager re-read.
///
/// A circle's snapshot is marked stale by every ingest path, but only a view body reading it
/// triggered the re-read, and a view body runs only when something publishes. A circle on screen
/// (the active one, or one a view read within the window) therefore re-reads itself; circles nobody
/// is looking at stay lazy so a burst of ingests never decrypts every DM.
enum WatchedReload {
    static let windowMs: UInt64 = 120_000

    static func circlesToReload(stale: Set<String>, watchedAt: [String: UInt64],
                                activeCircleId: String, nowMs: UInt64) -> [String] {
        stale.filter { cid in
            cid == activeCircleId || (watchedAt[cid].map { nowMs &- $0 <= windowMs } ?? false)
        }.sorted()
    }
}

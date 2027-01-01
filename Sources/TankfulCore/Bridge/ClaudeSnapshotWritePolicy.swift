import Foundation

/// Decides whether a status-line payload may replace the snapshot already on disk.
///
/// Every open Claude Code session runs the bridge and they all share one file. A session only
/// knows the limits from its own last response, so the last one to write is not always the newest.
public enum ClaudeSnapshotWritePolicy {
    /// An unchanged reading is still re-stamped once a minute, so the panel can tell that
    /// Claude Code is reporting.
    static let restampInterval: TimeInterval = 60
    /// Reset times closer than this name the same window.
    static let resetTolerance: TimeInterval = 60

    private enum Order {
        case older, same, newer
    }

    public static func shouldWrite(
        _ incoming: StatusLineRateLimitParser.ParsedRateLimits,
        over existing: ClaudeSnapshotFile.DecodedSnapshot?,
        now: Date
    ) -> Bool {
        // A snapshot the app refuses to show has nothing worth protecting.
        guard let existing,
              existing.version <= ClaudeSnapshotFile.currentVersion,
              existing.capturedAt <= now.addingTimeInterval(restampInterval) else { return true }

        let incomingReadings = readings(windows: incoming.windows, extras: incoming.extras)
        let existingReadings = readings(windows: existing.windows, extras: existing.extraWindows)
        let pairs = incomingReadings.compactMap { id, reading in
            existingReadings[id].map { (incoming: reading, existing: $0) }
        }

        // One account has one live window of each kind, so two live ones that reset at different
        // times come from different accounts, and the numbers cannot be compared.
        if pairs.contains(where: { isDifferentAccount($0.incoming, $0.existing, now: now) }) { return true }

        // Usage only climbs until a window resets, so any window that moved forward makes the
        // whole payload newer. That also recovers when a limit is lowered mid-window.
        let orders = pairs.map { order(of: $0.incoming, comparedTo: $0.existing) }
        if orders.contains(.newer) { return true }
        if orders.contains(.older) { return false }

        guard incoming.canonicalHash == existing.sourceHash else { return true }
        // A live response would carry the next window, so this is a repeat of an old reading.
        if incomingReadings.values.contains(where: { $0.hasElapsed(now: now) }) { return false }
        return now.timeIntervalSince(existing.capturedAt) >= restampInterval
    }

    private static func readings(windows: [RateWindow], extras: [ExtraWindow]) -> [String: ExtraWindow] {
        let named = windows.map {
            ExtraWindow(id: ClaudeWindowID.id(for: $0.kind), usedPercent: $0.usedPercent, resetsAt: $0.resetsAt)
        }
        return Dictionary((named + extras).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func isDifferentAccount(_ incoming: ExtraWindow, _ existing: ExtraWindow, now: Date) -> Bool {
        guard let incomingReset = incoming.resetsAt, let existingReset = existing.resetsAt else { return false }
        return incomingReset > now && existingReset > now
            && abs(incomingReset.timeIntervalSince(existingReset)) > resetTolerance
    }

    private static func order(of incoming: ExtraWindow, comparedTo existing: ExtraWindow) -> Order {
        // Without both reset times there is no telling which window a percentage belongs to.
        guard let incomingReset = incoming.resetsAt, let existingReset = existing.resetsAt else { return .same }
        let shift = incomingReset.timeIntervalSince(existingReset)
        if abs(shift) > resetTolerance { return shift > 0 ? .newer : .older }
        if incoming.usedPercent == existing.usedPercent { return .same }
        return incoming.usedPercent > existing.usedPercent ? .newer : .older
    }
}

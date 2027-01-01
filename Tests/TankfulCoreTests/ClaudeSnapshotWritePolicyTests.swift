import Foundation
import Testing
@testable import TankfulCore

@Suite struct ClaudeSnapshotWritePolicyTests {
    private typealias Parsed = StatusLineRateLimitParser.ParsedRateLimits

    private let now = TestSupport.date("2026-08-03T12:00:00Z")
    private var fiveHourReset: Date { now.addingTimeInterval(2 * 3600) }
    private var weeklyReset: Date { now.addingTimeInterval(3 * 86400) }

    /// Goes through the real parser, so the hash is the one the bridge would compare.
    private func payload(
        fiveHour: Double, fiveHourReset: Date? = nil,
        weekly: Double, weeklyReset: Date? = nil,
        opus: Double? = nil
    ) throws -> Parsed {
        func window(_ percent: Double, _ reset: Date) -> [String: Any] {
            ["used_percentage": percent, "resets_at": Int(reset.timeIntervalSince1970)]
        }
        var limits = [
            "five_hour": window(fiveHour, fiveHourReset ?? self.fiveHourReset),
            "seven_day": window(weekly, weeklyReset ?? self.weeklyReset)
        ]
        if let opus { limits["seven_day_opus"] = window(opus, weeklyReset ?? self.weeklyReset) }
        let data = try JSONSerialization.data(withJSONObject: ["rate_limits": limits])
        return try #require(StatusLineRateLimitParser.parse(stdin: data))
    }

    /// Goes through the real file format, since that is what the bridge reads back.
    private func onDisk(_ parsed: Parsed, age: TimeInterval = 5) throws -> ClaudeSnapshotFile.DecodedSnapshot {
        try ClaudeSnapshotFile.decode(ClaudeSnapshotFile.encode(parsed, capturedAt: now.addingTimeInterval(-age)))
    }

    private func shouldWrite(_ incoming: Parsed, over existing: ClaudeSnapshotFile.DecodedSnapshot?) -> Bool {
        ClaudeSnapshotWritePolicy.shouldWrite(incoming, over: existing, now: now)
    }

    @Test func theFirstReadingIsWritten() throws {
        #expect(try shouldWrite(payload(fiveHour: 10, weekly: 5), over: nil))
    }

    // MARK: - Same window

    @Test func anIdleSessionCannotOverwriteANewerReading() throws {
        let newer = try onDisk(payload(fiveHour: 62, weekly: 40), age: 300)
        #expect(try !shouldWrite(payload(fiveHour: 35, weekly: 33), over: newer))
    }

    @Test func oneLowerWindowIsEnoughToMarkAPayloadOld() throws {
        let newer = try onDisk(payload(fiveHour: 62, weekly: 40), age: 300)
        #expect(try !shouldWrite(payload(fiveHour: 62, weekly: 39), over: newer))
    }

    @Test func higherUsageIsWrittenAtOnce() throws {
        let older = try onDisk(payload(fiveHour: 35, weekly: 33))
        #expect(try shouldWrite(payload(fiveHour: 36, weekly: 33), over: older))
    }

    @Test func aPerModelWindowCountsToo() throws {
        let existing = try onDisk(payload(fiveHour: 35, weekly: 33, opus: 20), age: 300)
        #expect(try shouldWrite(payload(fiveHour: 35, weekly: 33, opus: 21), over: existing))
        #expect(try !shouldWrite(payload(fiveHour: 35, weekly: 33, opus: 19), over: existing))
    }

    @Test func resetTimesASecondApartAreTheSameWindow() throws {
        let newer = try onDisk(payload(fiveHour: 62, weekly: 40), age: 300)
        let older = try payload(fiveHour: 35, fiveHourReset: fiveHourReset.addingTimeInterval(1), weekly: 33)
        #expect(!shouldWrite(older, over: newer))
    }

    // MARK: - Reset

    @Test func aNewWindowReplacesTheOldOneEvenThoughItsUsageIsLower() throws {
        let lastWindow = try onDisk(payload(
            fiveHour: 90, fiveHourReset: now.addingTimeInterval(-60), weekly: 40
        ))
        #expect(try shouldWrite(payload(fiveHour: 1, weekly: 40), over: lastWindow))
    }

    @Test func aReadingFromBeforeTheResetCannotReplaceTheNewWindow() throws {
        let current = try onDisk(payload(fiveHour: 1, weekly: 40), age: 300)
        let beforeReset = try payload(fiveHour: 90, fiveHourReset: now.addingTimeInterval(-60), weekly: 40)
        #expect(!shouldWrite(beforeReset, over: current))
    }

    @Test func repeatingAnElapsedWindowDoesNotMakeItLookRecent() throws {
        let elapsed = try payload(fiveHour: 90, fiveHourReset: now.addingTimeInterval(-60), weekly: 40)
        #expect(try !shouldWrite(elapsed, over: onDisk(elapsed, age: 3600)))
    }

    @Test func aWeeklyLimitLoweredMidWindowRecoversOnceTheFiveHourWindowMoves() throws {
        let existing = try onDisk(payload(fiveHour: 35, weekly: 80))
        #expect(try shouldWrite(payload(fiveHour: 36, weekly: 0), over: existing))
    }

    // MARK: - Accounts

    @Test func switchingAccountsReplacesTheSnapshotWhateverTheNumbers() throws {
        let firstAccount = try onDisk(payload(fiveHour: 62, weekly: 40))
        let resetsEarlier = try payload(
            fiveHour: 3, fiveHourReset: fiveHourReset.addingTimeInterval(-3600),
            weekly: 2, weeklyReset: weeklyReset.addingTimeInterval(-86400)
        )
        #expect(shouldWrite(resetsEarlier, over: firstAccount))
    }

    // MARK: - Re-stamping

    @Test func anUnchangedReadingIsRestampedOnceAMinute() throws {
        let reading = try payload(fiveHour: 35, weekly: 33)
        #expect(try !shouldWrite(reading, over: onDisk(reading, age: 59)))
        #expect(try shouldWrite(reading, over: onDisk(reading, age: 60)))
    }

    @Test func aSnapshotTheAppCannotShowIsAlwaysReplaced() throws {
        let lower = try payload(fiveHour: 35, weekly: 33)
        let higher = try payload(fiveHour: 62, weekly: 40)
        #expect(try shouldWrite(lower, over: onDisk(higher, age: -3600)))

        let json = try #require(String(data: ClaudeSnapshotFile.encode(higher, capturedAt: now), encoding: .utf8))
        let fromNewerBridge = json.replacingOccurrences(of: #""version":1"#, with: #""version":2"#)
        #expect(shouldWrite(lower, over: try ClaudeSnapshotFile.decode(Data(fromNewerBridge.utf8))))
    }
}

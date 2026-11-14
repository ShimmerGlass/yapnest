import Foundation
import Testing
@testable import YapnestKit

struct LastSeenRulesTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let english = Locale(identifier: "en_US")

    /// A contact who has just gone offline used to show "Last seen 0 seconds ago".
    @Test func justLeftSaysJustNow() {
        #expect(LastSeenRules.phrase(seen: now, now: now, locale: english) == "Last seen just now")
        #expect(LastSeenRules.phrase(seen: now.addingTimeInterval(-59), now: now, locale: english) == "Last seen just now")
    }

    @Test func aServerClockAheadOfOursSaysJustNow() {
        #expect(LastSeenRules.phrase(seen: now.addingTimeInterval(5), now: now, locale: english) == "Last seen just now")
    }

    @Test func fromAMinuteCountsTheTime() {
        #expect(LastSeenRules.phrase(seen: now.addingTimeInterval(-60), now: now, locale: english) == "Last seen 1 minute ago")
        #expect(LastSeenRules.phrase(seen: now.addingTimeInterval(-2 * 3600), now: now, locale: english) == "Last seen 2 hours ago")
        #expect(LastSeenRules.phrase(seen: now.addingTimeInterval(-2 * 3600 + 5), now: now, locale: english) == "Last seen 2 hours ago")
    }
}

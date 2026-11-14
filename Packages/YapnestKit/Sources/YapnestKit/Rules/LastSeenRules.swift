import Foundation

/// How the chat's header words when an offline contact was last seen.
public enum LastSeenRules {
    /// Under this, the contact only just left. The header redraws once a
    /// minute, so counting seconds would leave it stuck on "0 seconds ago".
    public static let justNow: TimeInterval = 60

    /// A server's clock running ahead of ours can put `seen` in the future,
    /// which would read "in 3 seconds"; that also counts as just now.
    public static func phrase(seen: Date, now: Date, locale: Locale = .current) -> String {
        if now.timeIntervalSince(seen) < justNow { return "Last seen just now" }
        // Rounded like SwiftUI's relative format, unlike RelativeDateTimeFormatter,
        // which calls an hour and 59 minutes "1 hour ago".
        let style = Date.AnchoredRelativeFormatStyle(anchor: seen, presentation: .numeric, locale: locale)
        return "Last seen \(style.format(now))"
    }
}

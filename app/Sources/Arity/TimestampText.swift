import SwiftUI

/// A relative timestamp that refreshes once a minute while visible, so "just now"
/// does not stay stale on an idle thread. Formats against the actual render
/// instant: `TimelineView(.everyMinute)`'s own date is the start of the minute,
/// which would show a timestamp from this minute as "in N seconds".
struct RelativeTimeText: View {
    let ms: Int64

    var body: some View {
        TimelineView(.everyMinute) { _ in
            Text(relativeTimestamp(ms))
        }
    }
}

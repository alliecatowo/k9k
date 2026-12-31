import Foundation

/// Display entry pairing a retained log line with its stable, monotonic
/// 1-based sequence ID so SwiftUI row identity does not shift when older
/// lines are evicted at the 10,000-line cap.
struct LogVisibleLine: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
}

/// Bounded rolling log buffer helper shared by `ClusterStore`, `LogStreamView`,
/// and regression tests. `appendedCount` increases monotonically for every
/// received line even after `lines` reaches `maximumLines` and older entries
/// are evicted.
enum LogLineBuffer {
    static let defaultMaximumLines = 10_000

    static func append(
        _ line: String,
        to lines: inout [String],
        droppedCount: inout Int,
        appendedCount: inout Int,
        maximumLines: Int = defaultMaximumLines
    ) {
        appendBatch(
            [line],
            to: &lines,
            droppedCount: &droppedCount,
            appendedCount: &appendedCount,
            maximumLines: maximumLines
        )
    }

    static func appendBatch(
        _ batch: [String],
        to lines: inout [String],
        droppedCount: inout Int,
        appendedCount: inout Int,
        maximumLines: Int = defaultMaximumLines
    ) {
        guard !batch.isEmpty else { return }
        lines.append(contentsOf: batch)
        appendedCount += batch.count
        let limit = max(0, maximumLines)
        if lines.count > limit {
            let overflow = lines.count - limit
            lines.removeFirst(overflow)
            droppedCount += overflow
        }
    }

    /// Projects retained log lines with stable monotonic IDs derived from
    /// `appendedCount` and optionally applies a case-insensitive substring filter.
    static func visibleLines(
        in lines: [String],
        appendedCount: Int,
        filter: String = ""
    ) -> [LogVisibleLine] {
        let baseID = max(0, appendedCount - lines.count)
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return lines.enumerated().map { offset, line in
                LogVisibleLine(id: baseID + offset + 1, text: line)
            }
        }
        return lines.enumerated().compactMap { offset, line in
            guard line.localizedCaseInsensitiveContains(query) else { return nil }
            return LogVisibleLine(id: baseID + offset + 1, text: line)
        }
    }

    /// Returns the monotonic ID of the newest retained line matching `filter`
    /// without allocating an array of all visible lines.
    static func latestVisibleLineID(
        in lines: [String],
        appendedCount: Int,
        filter: String = ""
    ) -> Int? {
        guard !lines.isEmpty else { return nil }
        let baseID = max(0, appendedCount - lines.count)
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return baseID + lines.count
        }
        for offset in lines.indices.reversed() {
            if lines[offset].localizedCaseInsensitiveContains(query) {
                return baseID + offset + 1
            }
        }
        return nil
    }
}

/// Tracks whether `LogStreamView` should keep scrolling to the latest line or
/// accumulate unread matching lines for the "Jump to Latest" control.
struct LogTailState: Equatable, Sendable {
    var isFollowing: Bool
    var pendingLineCount: Int

    init(isFollowing: Bool = true, pendingLineCount: Int = 0) {
        self.isFollowing = isFollowing
        self.pendingLineCount = pendingLineCount
    }

    var showsJumpToLatest: Bool {
        !isFollowing && pendingLineCount > 0
    }

    @discardableResult
    mutating func handleAppendedLineCountChange(from previousCount: Int, to count: Int) -> Bool {
        guard count > previousCount else { return false }
        if isFollowing {
            pendingLineCount = 0
            return true
        }
        pendingLineCount += count - previousCount
        return false
    }

    @discardableResult
    mutating func setFollowing(_ following: Bool) -> Bool {
        isFollowing = following
        guard following else { return false }
        pendingLineCount = 0
        return true
    }

    @discardableResult
    mutating func jumpToLatest() -> Bool {
        isFollowing = true
        pendingLineCount = 0
        return true
    }

    mutating func resetPending() {
        pendingLineCount = 0
    }
}

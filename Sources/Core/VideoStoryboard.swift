import Foundation
import YouTubeTVKit

/// Core selects the preview level and expands the sheet URLs. The player only selects a crop.
public struct VideoStoryboard: Equatable, Codable, Sendable {
    public struct Frame: Hashable, Codable, Sendable {
        let sheetURL: URL
        let x, y, width, height: Int
    }

    private let sheets: [URL]
    private let width, height, count, columns, rows: Int
    private let interval: Double

    init?(_ board: YouTubeTVStoryboard) {
        guard board.count > 0, board.columns > 0, board.rows > 0, board.width > 0, board.height > 0,
              !board.sheets.isEmpty else { return nil }
        sheets = board.sheets
        width = board.width
        height = board.height
        columns = board.columns
        rows = board.rows
        count = board.count
        interval = board.intervalSeconds > 0 ? board.intervalSeconds : board.durationSeconds / Double(board.count)
        guard interval > 0 else { return nil }
    }

    public func frame(at seconds: Double) -> Frame? {
        guard seconds.isFinite,
              let index = Int(exactly: min(Double(count - 1), max(0, seconds / interval)).rounded(.down))
        else { return nil }
        let row = index / columns
        let sheet = row / rows
        guard sheets.indices.contains(sheet), let url = HTTPStreamResolver.mediaURL(sheets[sheet].absoluteString) else { return nil }
        let (x, overflowX) = (index % columns).multipliedReportingOverflow(by: width)
        let (y, overflowY) = (row % rows).multipliedReportingOverflow(by: height)
        guard !overflowX, !overflowY else { return nil }
        return Frame(sheetURL: url, x: x, y: y, width: width, height: height)
    }
}

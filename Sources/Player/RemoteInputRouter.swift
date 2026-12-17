import Foundation

/// Recorded hardware input event for `Settings › Diagnostics › Remote Input Tester`.
public struct RecordedRemoteEvent: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let channel: String
    public let name: String

    public init(timestamp: Date = Date(), channel: String, name: String) {
        self.timestamp = timestamp
        self.channel = channel
        self.name = name
    }
}

import Foundation
import YouTubeTVKit

/// Converts what YouTubeTVKit reports into the app's own models.
enum YouTubeTVMapping {
    static func video(_ video: YouTubeTVVideo) -> YouTubeVideo {
        YouTubeVideo(
            id: video.id,
            title: video.title,
            channelID: video.channelID ?? "",
            channelTitle: video.channelTitle ?? "",
            thumbnailURL: video.thumbnailURL?.absoluteString,
            durationSeconds: video.durationSeconds ?? 0,
            publishedLabel: video.publishedLabel ?? "",
            viewCountLabel: video.viewCountLabel ?? "",
            isLive: video.isLive,
            isShort: video.isShort
        )
    }

    static func channel(_ channel: YouTubeTVChannel) -> YouTubeChannel {
        YouTubeChannel(
            id: channel.id,
            title: channel.title,
            handle: channel.handle,
            avatarURL: channel.avatarURL?.absoluteString
        )
    }

    /// Some saved-playlist responses include a shortcut to the separate History tab.
    static func libraryPlaylist(_ playlist: YouTubeTVPlaylist) -> YouTubePlaylist? {
        let title = playlist.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["FEhistory", "HL", "VLHL"].contains(playlist.id) { return nil }
        // Only fall back to the title for feed shortcuts. A saved album or playlist can be called History.
        if playlist.id.isEmpty || playlist.id.hasPrefix("FE"), title == "history" || title == "watch history" { return nil }
        return YouTubePlaylist(
            id: playlist.id,
            title: playlist.title,
            itemCount: playlist.videoCount ?? 0,
            thumbnailURL: playlist.thumbnailURL?.absoluteString,
            channelTitle: playlist.channelTitle ?? ""
        )
    }
}

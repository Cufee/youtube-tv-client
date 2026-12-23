import Foundation
import YouTubeTVKit

/// Converts what YouTubeTVKit reports into the app's own models.
enum YouTubeTVMapping {
    private static func text(_ values: String?...) -> String? {
        values.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    private static func image(_ thumbnails: [YouTubeTVThumbnail]) -> String? {
        thumbnails.filter { $0.sprite == nil }.max { ($0.width ?? 0) < ($1.width ?? 0) }?.url.absoluteString
    }

    /// Sections set the order. Either source may have videos or owner links the other lacks.
    static func videos(_ cards: [YouTubeTVCard], page: YouTubeTVPage? = nil, owner: YouTubeChannel? = nil) -> [YouTubeVideo] {
        let listed = page?.videos ?? []
        let listingsByID = Dictionary(grouping: listed, by: \.id)
        let cardsByID = Dictionary(grouping: cards, by: \.id)
        var seen = Set<String>()
        var videos: [YouTubeVideo] = []
        for id in listed.map(\.id) + cards.map(\.id) where !id.isEmpty && seen.insert(id).inserted {
            let copies = cardsByID[id] ?? []
            let listings = listingsByID[id] ?? []
            guard !copies.contains(where: { $0.isPlayable == false }) else { continue }
            let item = listings.first { text($0.title) != nil } ?? listings.first
            let card = copies.first { text($0.title) != nil } ?? copies.first
            guard let title = text(card?.title, item?.title) else { continue }
            let linked = copies.first { text($0.channelID) != nil }
            let listedOwner = listings.first { text($0.channelID) != nil }
            let link = text(linked?.channelID, listedOwner?.channelID)
            let channelID = link ?? owner?.id ?? ""
            let channel = owner?.id == channelID ? owner : nil
            let byline = text(linked?.channelTitle, text(listedOwner?.channelID) == link ? listedOwner?.channelTitle : nil,
                              text(card?.channelID) == nil ? card?.channelTitle : nil, text(item?.channelID) == nil ? item?.channelTitle : nil)
            let avatar = copies.first { $0.ownerAvatar != nil && text($0.channelID) == link }?.ownerAvatar
            // A byline can credit a different channel without linking it. An explicit ID wins.
            let usePageAvatar = link != nil || byline == nil
                || byline?.compare(channel?.title ?? "", options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            var result = YouTubeVideo(
                id: id, title: title, channelID: channelID,
                channelTitle: byline ?? channel?.title ?? "",
                channelAvatarURL: avatar?.url.absoluteString ?? (usePageAvatar ? channel?.avatarURL : nil),
                thumbnailURL: card.flatMap { image($0.thumbnails) } ?? item?.thumbnailURL?.absoluteString
                    ?? PublicYouTubeBrowseClient.standardYouTubeThumbnail(videoID: id, hd: false),
                durationSeconds: card?.durationSeconds ?? item?.durationSeconds ?? 0,
                publishedLabel: text(card?.publishedLabel, item?.publishedLabel) ?? "",
                viewCountLabel: text(card?.viewCountLabel, item?.viewCountLabel) ?? "",
                isLive: card?.contentKind.kind == "stream" || item?.isLive == true,
                isShort: card?.contentKind.kind == "short" || item?.isShort == true
            )
            result.contentKind = card?.contentKind.kind
            result.contentKindSource = card?.contentKind.source
            videos.append(result)
        }
        return videos
    }

    static func chapter(_ chapter: YouTubeTVVideoMetadata.Chapter) -> VideoChapter {
        var result = VideoChapter(title: chapter.title, startSeconds: chapter.startSeconds, endSeconds: chapter.endSeconds)
        if let url = image(chapter.thumbnails) {
            result.thumbnailURL = URL(string: url)
        } else if let thumbnail = chapter.thumbnails.first, let crop = thumbnail.sprite {
            result.thumbnailFrame = .init(sheetURL: thumbnail.url, x: crop.x, y: crop.y, width: crop.width, height: crop.height)
        }
        return result
    }

    static func owner(metadata: YouTubeTVVideoMetadata?, details: YouTubeTVVideoDetails? = nil) -> YouTubeChannel? {
        guard let id = text(metadata?.channelID, details?.channel?.id) else { return nil }
        let channel = details?.channel?.id == id ? details?.channel : nil
        return YouTubeChannel(id: id, title: text(metadata?.channelTitle, channel?.title) ?? "",
                              avatarURL: channel?.avatarURL?.absoluteString)
    }

    /// Any of the player, next response or original card may be the only one with a given field.
    static func enriched(_ known: YouTubeVideo, metadata: YouTubeTVVideoMetadata?, details: YouTubeTVVideoDetails? = nil) -> YouTubeVideo {
        let channel = owner(metadata: metadata, details: details)
        let channelID = channel?.id ?? known.channelID
        let sameOwner = known.channelID.isEmpty || channelID == known.channelID
        let chapters = metadata?.chapters.map(chapter) ?? []
        var result = YouTubeVideo(
            id: known.id, title: text(metadata?.title, details?.title) ?? known.title,
            channelID: channelID,
            channelTitle: text(metadata?.channelTitle, channel?.title, sameOwner ? known.channelTitle : nil) ?? "",
            channelAvatarURL: channel?.avatarURL ?? (sameOwner ? known.channelAvatarURL : nil),
            descriptionText: text(metadata?.description) ?? known.descriptionText,
            thumbnailURL: metadata.flatMap { image($0.thumbnails) } ?? known.thumbnailURL,
            bannerURL: known.bannerURL,
            durationSeconds: (metadata?.durationSeconds).flatMap { $0 > 0 ? $0 : nil } ?? known.durationSeconds,
            publishedYear: known.publishedYear,
            publishedLabel: text(details?.publishedLabel, metadata?.publishedDate) ?? known.publishedLabel,
            viewCountLabel: text(details?.viewCountLabel) ?? known.viewCountLabel,
            chapters: chapters.isEmpty ? known.chapters : chapters, accentHex: known.accentHex,
            isLive: metadata?.isLive == true || details?.isLive == true || known.isLive,
            isShort: metadata?.contentKind.kind == "short" || known.isShort
        )
        if let kind = metadata?.contentKind, kind.kind != "unknown" || known.contentKind == nil {
            result.contentKind = kind.kind
            result.contentKindSource = kind.source
        } else {
            result.contentKind = known.contentKind
            result.contentKindSource = known.contentKindSource
        }
        return result
    }

    static func channelPage(_ known: YouTubeChannel, header: YouTubeTVChannelMetadata?, uploads: YouTubeTVChannelPage?) -> ChannelPage {
        let listed = uploads?.channel
        let channel = YouTubeChannel(
            id: known.id,
            title: text(header?.title, listed?.title, known.title) ?? "Channel",
            handle: text(header?.handle, listed?.handle, known.handle),
            subscriberLabel: text(header?.subscriberLabel, listed?.subscriberCountLabel) ?? known.subscriberLabel,
            avatarURL: header.flatMap { image($0.thumbnails) } ?? listed?.avatarURL?.absoluteString ?? known.avatarURL,
            uploadsPlaylistID: known.uploadsPlaylistID, likesPlaylistID: known.likesPlaylistID
        )
        return ChannelPage(
            channel: channel, bannerURL: header?.banner?.url.absoluteString ?? uploads?.bannerURL?.absoluteString,
            descriptionText: text(header?.description, uploads?.description) ?? "",
            videos: uploads.map { videos($0.uploadCards, page: $0.page, owner: channel) },
            continuation: uploads?.page.continuation
        )
    }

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
            subscriberLabel: channel.subscriberCountLabel ?? "",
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

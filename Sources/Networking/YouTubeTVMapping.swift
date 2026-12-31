import Foundation
import YouTubeTVKit

/// Converts what YouTubeTVKit reports into the app's own models.
enum YouTubeTVMapping {
    private static func text(_ values: String?...) -> String? {
        firstText(values)
    }

    private static func firstText(_ values: [String?]) -> String? {
        values.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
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
            guard !copies.contains(where: { $0.isPlayable == false && $0.access != .membersOnly }),
                  let title = firstText(copies.map(\.title) + listings.map(\.title)) else { continue }
            let owners = copies.map { (id: text($0.channelID), name: text($0.channelTitle)) }
                + listings.map { (id: text($0.channelID), name: text($0.channelTitle)) }
            let link = owners.first { $0.id != nil }?.id
            let channelID = link ?? owner?.id ?? ""
            let channel = owner?.id == channelID ? owner : nil
            let byline = owners.first { $0.id == link && $0.name != nil }?.name
                ?? owners.first { $0.id == nil && $0.name != nil }?.name
            let avatar = copies.first { $0.ownerAvatar != nil && text($0.channelID) == link }?.ownerAvatar
            // A byline can credit a different channel without linking it. An explicit ID wins.
            let usePageAvatar = link != nil || byline == nil
                || byline?.compare(channel?.title ?? "", options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            let kinds = copies.map(\.contentKind) + listings.map(\.contentKind)
            let kind = kinds.first { $0.kind == "short" || $0.kind == "stream" }
                ?? kinds.first { $0.kind == "movie" } ?? kinds.first { $0.kind != "unknown" } ?? kinds.first
            let duration = (copies.compactMap(\.durationSeconds) + listings.compactMap(\.durationSeconds)).first { $0 > 0 }
            var result = YouTubeVideo(
                id: id, title: title, channelID: channelID,
                channelTitle: byline ?? channel?.title ?? "",
                channelAvatarURL: avatar?.url.absoluteString ?? (usePageAvatar ? channel?.avatarURL : nil),
                thumbnailURL: image(copies.flatMap(\.thumbnails)) ?? listings.compactMap(\.thumbnailURL).first?.absoluteString
                    ?? PublicYouTubeBrowseClient.standardYouTubeThumbnail(videoID: id, hd: false),
                durationSeconds: duration ?? 0,
                publishedLabel: firstText(copies.map(\.publishedLabel) + listings.map(\.publishedLabel)) ?? "",
                viewCountLabel: firstText(copies.map(\.viewCountLabel) + listings.map(\.viewCountLabel)) ?? "",
                isLive: kinds.contains { $0.kind == "stream" } || listings.contains(where: \.isLive),
                isShort: kinds.contains { $0.kind == "short" } || listings.contains(where: \.isShort)
            )
            result.isUpcoming = listings.contains(where: \.isUpcoming)
            result.contentKind = kind?.kind
            result.contentKindSource = kind?.source
            let gates = copies.compactMap(\.access) + listings.compactMap(\.access)
            result.access = gates.contains(.offer) ? .offer : gates.first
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

    /// Whether the names of a shared video, "A, B and C", have this one.
    private static func lists(_ names: String, _ name: String) -> Bool {
        let commas = { (text: String) in
            ", " + text.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: " and ", with: ", ") + ", "
        }
        return commas(names).contains(commas(name))
    }

    /// Any of the player, next response or original card may be the only one with a given field.
    static func enriched(_ known: YouTubeVideo, metadata: YouTubeTVVideoMetadata?, details: YouTubeTVVideoDetails? = nil) -> YouTubeVideo {
        let channel = owner(metadata: metadata, details: details)
        let channelID = channel?.id ?? known.channelID
        let sameOwner = known.channelID.isEmpty || channelID == known.channelID
        let ownerTitle = text(metadata?.channelTitle, channel?.title)
        // The player names only the uploader of a video that several channels share.
        let knownNames = sameOwner && ownerTitle.map { lists(known.channelTitle, $0) } ?? true ? known.channelTitle : nil
        let chapters = metadata?.chapters.map(chapter) ?? []
        var result = YouTubeVideo(
            id: known.id, title: text(metadata?.title, details?.title) ?? known.title,
            channelID: channelID,
            channelTitle: text(knownNames, ownerTitle) ?? "",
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
        result.access = known.access
        result.isUpcoming = known.isUpcoming
        if let kind = metadata?.contentKind, kind.kind != "unknown" || known.contentKind == nil {
            result.contentKind = kind.kind
            result.contentKindSource = kind.source
        } else {
            result.contentKind = known.contentKind
            result.contentKindSource = known.contentKindSource
        }
        return result
    }

    static func channelPage(_ known: YouTubeChannel, header: YouTubeTVChannelMetadata?, uploads: YouTubeTVUploadsPage?) -> ChannelPage {
        let owners = (uploads?.cards ?? []).filter { $0.channelID == known.id }
        let channel = YouTubeChannel(
            id: known.id,
            title: firstText([header?.title, known.title] + owners.map(\.channelTitle)) ?? "Channel",
            handle: text(header?.handle, known.handle),
            subscriberLabel: text(header?.subscriberLabel) ?? known.subscriberLabel,
            avatarURL: header.flatMap { image($0.thumbnails) } ?? known.avatarURL ?? owners.compactMap(\.ownerAvatar).first?.url.absoluteString,
            uploadsPlaylistID: known.uploadsPlaylistID, likesPlaylistID: known.likesPlaylistID
        )
        return ChannelPage(
            channel: channel, bannerURL: header?.banner?.url.absoluteString,
            descriptionText: text(header?.description) ?? "",
            videos: uploads.map { videos($0.cards, owner: channel) },
            continuation: uploads?.continuation
        )
    }

    static func video(_ video: YouTubeTVVideo) -> YouTubeVideo {
        var result = YouTubeVideo(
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
        result.contentKind = video.contentKind.kind
        result.isUpcoming = video.isUpcoming
        result.contentKindSource = video.contentKind.source
        result.access = video.access
        return result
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

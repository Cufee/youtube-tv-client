import SwiftUI
import TVPlayerKit
import TVUIKit

enum YouTubePanel: String { case chapters, queue }

struct YouTubePlayerPanel: View {
    let panel: YouTubePanel
    let appState: AppState
    let chapters: [VideoChapter]
    let model: PlayerUIModel
    @ScaledMetric(relativeTo: .caption) private var captionRoom: CGFloat = 160

    var body: some View {
        switch panel {
        case .queue:
            // A direct link can start a video before a phone adds a queue.
            let current = appState.activeVideo
            let queue = appState.activeQueue
            let items = if let current, !queue.contains(where: { $0.id == current.id }) { [current] + queue } else { queue }
            PlayerEpisodesRow(
                model: model, heading: "Queue", items: items,
                currentID: current?.id, height: 28 + Theme.videoCardSize.height + captionRoom,
                onSelect: { item in
                    if item.id != current?.id { appState.startPlayback(video: item, queue: .current) }
                }
            ) { item in
                VideoCardLabel(
                    video: appState.numbers.filled(item), progress: appState.progressByVideoID[item.id],
                    nowPlaying: item.id == current?.id, watched: appState.completedVideoIDs.contains(item.id)
                )
                .accessibilityAddTraits(item.id == current?.id ? .isSelected : [])
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Queue")
            .accessibilityIdentifier("player_panel")
        case .chapters:
            let current = PlayerUXLogic.currentChapter(at: appState.playerSnapshot.positionSeconds, in: chapters)
            let storyboard = appState.activeStream?.storyboard
            PlayerEpisodesRow(
                model: model, heading: "Chapters", items: chapters,
                currentID: current?.id ?? chapters.first?.id, height: 28 + 180 + captionRoom,
                onSelect: { model.engine.seek(to: $0.startSeconds) }
            ) { chapter in
                ChapterCardLabel(
                    chapter: chapter,
                    frame: chapter.thumbnailFrame ?? storyboard?.frame(at: chapter.startSeconds + min(3, (chapter.endSeconds - chapter.startSeconds) / 2)),
                    isCurrent: chapter == current
                )
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chapter_\(Int(chapter.startSeconds))")
                .accessibilityAddTraits(chapter == current ? .isSelected : [])
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Chapters")
            .accessibilityIdentifier("player_panel")
        }
    }

    /// The gap under the panel.
    static let bottomInset: CGFloat = 64
}

/// One preview frame from a storyboard sheet. Shows nothing but its backdrop until the sheet for
/// this very frame has loaded, so a slow or missing sheet never leaves an older frame on screen.
struct StoryboardFrameView: View {
    let frame: VideoStoryboard.Frame?
    /// Large enough that sheets are never scaled down, so cells stay at their pixel positions.
    static let sheetPixelSize: CGFloat = 4096
    /// The sheet this view fetched. Kept here rather than read back from the cache, because cards
    /// waiting on one download are handed the sheet before it is in the cache, and redraw only once.
    @State private var loaded: (url: URL, image: CGImage)?

    private var sheet: CGImage? {
        guard let url = frame?.sheetURL else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return ImagePipeline.shared.cachedImage(for: url, maxPixelSize: Self.sheetPixelSize)?.bitmap
    }

    var body: some View {
        ZStack {
            // Opaque, so the picture behind the glass never passes for a preview.
            Rectangle().fill(Color(white: 0.14))
            if let frame, let sheet, let image = Self.cell(of: frame, in: sheet) {
                Image(image, scale: 1, label: Text("Preview frame"))
                    .resizable()
                    // YouTube's largest storyboard frames are 320×180, drawn here at up to 2.6×.
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .accessibilityIdentifier("seek_preview_frame")
            }
        }
        .clipped()
        .task(id: frame?.sheetURL) {
            // Returns at once when the sheet is cached, so the view always ends up holding it.
            guard let url = frame?.sheetURL, loaded?.url != url,
                  let image = await ImagePipeline.shared.image(for: url, maxPixelSize: Self.sheetPixelSize)?.bitmap
            else { return }
            loaded = (url, image)
        }
    }

    static func cell(of frame: VideoStoryboard.Frame, in sheet: CGImage) -> CGImage? {
        guard frame.x >= 0, frame.y >= 0, frame.width > 0, frame.height > 0 else { return nil }
        let cell = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
        // The last sheet of a video can be short; a cell past its edge has no frame.
        guard cell.maxX <= CGFloat(sheet.width), cell.maxY <= CGFloat(sheet.height) else { return nil }
        return sheet.cropping(to: cell)
    }
}


/// A chapter in the Chapters panel: its preview frame, start time and title. Focus is the system's
/// lift, shadow and edge shine on the frame, as on a video card; the title keeps its size and place.
private struct ChapterCardLabel: View {
    let chapter: VideoChapter
    let frame: VideoStoryboard.Frame?
    let isCurrent: Bool
    @ScaledMetric(relativeTo: .caption2) private var dotLift: CGFloat = 8

    var body: some View {
        let size = CGSize(width: 320, height: 180)
        TVCardLabel(size: size, cornerRadius: Theme.cardRadius, spacing: 10) {
            Group {
                if let url = chapter.thumbnailURL {
                    CachedArtworkView(urlString: url.absoluteString, maxPixelSize: ArtworkSize.thumbnail, contentMode: .fill) {
                        StoryboardFrameView(frame: frame)
                    }
                } else {
                    StoryboardFrameView(frame: frame)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        } caption: {
            // On the title's first line: its middle sits a third of the text size above the baseline.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if isCurrent {
                    Circle().fill(Theme.youtubeRed).frame(width: 10, height: 10)
                        .alignmentGuide(.firstTextBaseline) { [dotLift] in $0[VerticalAlignment.center] + dotLift }
                }
                // Two lines of room at any text size, so cards line up and titles aren't cut to one line.
                Text(chapter.title)
                    .font(.tv(.caption2).weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
            }
        }
        .overlay(alignment: .topLeading) {
            Text(YouTubeVideo.formatDuration(chapter.startSeconds))
                .font(.tv(.caption2).weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.black.opacity(0.7), in: Capsule())
                .padding(8)
                .frame(height: size.height, alignment: .bottom)
        }
    }
}

struct YouTubePlayerOverlay: View {
    let appState: AppState
    let model: PlayerUIModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .headline) private var captionTextSize: CGFloat = 38
    @ScaledMetric(relativeTo: .caption) private var panelTextHeight: CGFloat = 300

    // The kit draws its controls above this slot, without reporting their measured heights.
    private var captionBottomInset: CGFloat {
        if let panel = model.activePanel {
            switch panel {
            case .custom:
                return YouTubePlayerPanel.bottomInset + 360 + panelTextHeight
            default:
                return 600
            }
        }
        if model.showsHUD { return PlayerLayout.bottomInset + 260 }
        if model.mode == .upNextVisible { return PlayerLayout.promptBottom + 260 }
        if model.mode == .skipPillVisible || model.showsStallChangeSourcePrompt { return PlayerLayout.promptBottom + 94 }
        return 90
    }

    /// A subtitle as the system styled it, for the stream's own (see `PlaybackCaptionRun`): the
    /// colours, weight, slant, underline, size and typeface of the viewer's Subtitles & Captioning
    /// settings and of the stream. A caption file's has no such styling and takes the player's.
    private func captionText(_ caption: String, runs: [PlaybackCaptionRun], pictureHeight: CGFloat) -> AttributedString {
        guard !runs.isEmpty else { return AttributedString(caption) }
        var text = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            if let color = run.foreground { part.foregroundColor = Color(red: color.red, green: color.green, blue: color.blue, opacity: color.alpha) }
            // Behind this stretch's own letters, inside what the whole subtitle sits on.
            if let color = run.characterBackground, color.alpha > 0 {
                part.backgroundColor = Color(red: color.red, green: color.green, blue: color.blue, opacity: reduceTransparency ? 1 : color.alpha)
            }
            if run.isUnderlined { part.underlineStyle = .single }
            // The size the system resolved is a share of the picture's height, the viewer's text
            // size setting for subtitles included. It still grows with the app's text size.
            let base = run.baseSizeFraction.map { $0 * pictureHeight * captionTextSize / 38 } ?? captionTextSize
            // A name with a leading dot is the system's own typeface.
            let family = run.fontFamily.flatMap { $0.hasPrefix(".") ? nil : $0 }
            if run.isBold || run.isItalic || run.relativeSize != 1 || family != nil || run.genericFamily != nil || run.baseSizeFraction != nil {
                let size = base * run.relativeSize
                // The typeface the style names, or else the face the system's own captions use
                // for the kind it asks for: its two monospaced kinds differ, and its cursive is
                // not its serif. Fantasy is a kind the system has no face for.
                var font: Font
                if let family {
                    font = .custom(family, fixedSize: size)
                } else if let face = run.genericFamily?.systemFace(size: size) {
                    font = Font(face)
                } else {
                    font = .system(size: size, design: run.genericFamily == .fantasy ? .rounded : .default)
                }
                font = font.weight(run.isBold ? .bold : .semibold)
                part.font = run.isItalic ? font.italic() : font
            }
            text += part
        }
        return text
    }

    /// What a subtitle sits on: the background the system resolved for the stream's own, which
    /// is none at all for a style without one, or the player's for a caption file's. Opaque with
    /// Reduce Transparency on, whatever the style.
    private func captionBackground(_ runs: [PlaybackCaptionRun]) -> Color {
        let resolved = runs.compactMap(\.background)
        guard let color = resolved.first(where: { $0.alpha > 0 }) ?? resolved.first else {
            // The style gave the letters a background and the subtitle none: the letters' is
            // all there is. With neither, the player's own.
            if !reduceTransparency, runs.contains(where: { $0.characterBackground != nil }) { return .clear }
            return .black.opacity(reduceTransparency ? 1 : 0.72)
        }
        if reduceTransparency {
            return color.alpha > 0 ? Color(red: color.red, green: color.green, blue: color.blue) : .black
        }
        return Color(red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)
    }

    /// How the letters of the stream's own subtitle are set off from the picture, as the viewer's
    /// style has it. An outline is what makes a style without a background readable.
    @ViewBuilder
    private func captionEdge(_ text: Text, _ edge: PlaybackCaptionRun.Edge) -> some View {
        switch edge {
        case .none:
            text
        case .outline:
            text
                .shadow(color: .black, radius: 0, x: 2, y: 0)
                .shadow(color: .black, radius: 0, x: -2, y: 0)
                .shadow(color: .black, radius: 0, x: 0, y: 2)
                .shadow(color: .black, radius: 0, x: 0, y: -2)
        case .dropShadow:
            text.shadow(color: .black.opacity(0.9), radius: 2, x: 3, y: 3)
        case .raised:
            text.shadow(color: .black, radius: 0, x: 0, y: 2)
        case .depressed:
            text.shadow(color: .black, radius: 0, x: 0, y: -2)
        }
    }

    var body: some View {
        GeometryReader { picture in
            GeometryReader { room in
                if let caption = appState.playerSnapshot.captionText, model.mode != .error, model.mode != .loading,
                   !model.isScrubbing, room.size.height >= 160 {
                    let runs = appState.playerSnapshot.captionRuns
                    let text = captionText(caption, runs: runs, pictureHeight: picture.size.height)
                    captionEdge(Text(text), runs.first?.edge ?? .none)
                        // A text style (38 pt by default), so subtitles grow with the viewer's text size.
                        .font(.tv(.headline).weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(captionBackground(runs), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .frame(maxWidth: 1400)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .accessibilityLabel(caption)
                        .accessibilityIdentifier("player_caption")
                }
            }
            .padding(.bottom, captionBottomInset)
        }
        .allowsHitTesting(false)
    }
}

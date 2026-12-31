import SwiftUI
import TVUIKit

// MARK: - tvOS 27 Design System
// Near-black canvas, crisp white typography, artwork as the only colour,
// and one focus rule: the focused control is the only solid white pill.

enum Theme {
    static let canvas = Color(red: 0.027, green: 0.029, blue: 0.039)
    static let surface = TVStyle.surface
    static let surfaceStrong = Color.white.opacity(0.13)
    static let hairline = Color.white.opacity(0.10)
    static let textSecondary = TVStyle.textSecondary
    static let textTertiary = TVStyle.textTertiary
    static let progressTrack = Color.white.opacity(0.30)

    /// Subtle red accent used strictly for progress fills and live badges (never neon buttons).
    static let youtubeRed = Color(red: 0.90, green: 0.17, blue: 0.16)
    static let accent = Color.white

    // Layout, in points on a 1920×1080 screen, after Apple's own tvOS apps: pages sit inside the
    // safe area (80 at the sides, 60 top and bottom), their first card and first line of text at
    // x = 80, and four 16:9 cards with 40 pt gutters end exactly at the trailing safe-area edge.
    static let safeAreaSide = TVStyle.edge
    static let safeAreaTop: CGFloat = 60
    static let safeAreaBottom: CGFloat = 60

    // The rail copies the system sidebar: a glass pill naming the current section at the top-left,
    // and, while it has focus, a floating glass panel over the page.
    static let railInset: CGFloat = 37
    static let railPillTop: CGFloat = 50
    static let railPillHeight: CGFloat = 58
    static let railPanelWidth: CGFloat = 356
    static let railPanelPadding: CGFloat = 16
    static let railRowHeight: CGFloat = 66
    static let railRowGap: CGFloat = 10
    /// How far a page's content starts below the safe-area top, to clear the rail's pill.
    static let pageTop: CGFloat = 72

    /// Between neighbouring buttons in a row.
    static let controlGap: CGFloat = 20
    /// Match TVCardLabel's fixed clearance beneath a lifted thumbnail.
    static let captionGap = ceil(TVStyle.thumbSize.height * 0.05) + 8
    /// A heading to the items under it.
    static let titleGap: CGFloat = 22
    /// A grid row's captions to the next row's art.
    static let rowGap: CGFloat = 60
    /// One block of a page to the next block's heading.
    static let sectionGap = TVStyle.shelfGap
    /// A page's last element to the safe-area bottom.
    static let pageBottom: CGFloat = 40

    /// 16:9 YouTube video card: four across between the rail and the trailing safe-area edge.
    static let videoCardSize = TVStyle.thumbSize
    /// 16:9 Playlist tile
    static let playlistCardSize = TVStyle.thumbSize
    static let cardRadius = TVStyle.cardRadius

    // Text styles, so tvOS's Large Text setting scales them. On tvOS: title2 57, title3 48,
    // headline 38, callout 31, body 29, caption 25, caption2 23 (the smallest size used anywhere).
    static let pageTitle = Font.tv(.title3).weight(.bold)
    static let shelfTitle = TVStyle.shelfTitle
    static let cardTitle = TVStyle.cardTitle
    static let cardSubtitle = TVStyle.cardSubtitle
    static let message = Font.tv(.body).weight(.regular)
    static let fact = Font.tv(.callout).weight(.medium)
    static let badge = Font.tv(.caption2).weight(.semibold).monospacedDigit()
}

enum ArtworkSize {
    static let thumbnail: CGFloat = 960
    static let backdrop: CGFloat = 1920
    /// A 140 pt avatar is 280 px on a 4K screen, and larger while the system lifts it with focus.
    static let avatar: CGFloat = 400
}

// MARK: - Artwork (width-locked so aspect-fill never widens its container)

struct Artwork: View {
    let url: String?
    var maxPixelSize: CGFloat = ArtworkSize.thumbnail
    var tintHex: String? = nil
    var placeholderSymbol: String? = "play.rectangle"

    var body: some View {
        Color.clear
            .overlay {
                CachedArtworkView(urlString: url, maxPixelSize: maxPixelSize, contentMode: .fill) {
                    ArtworkPlaceholder(tintHex: tintHex, symbol: placeholderSymbol)
                }
            }
            .clipped()
    }
}

struct ArtworkPlaceholder: View {
    var tintHex: String? = nil
    var symbol: String? = nil

    var body: some View {
        let tint = Color(hex: tintHex) ?? Color(red: 0.24, green: 0.27, blue: 0.36)
        ZStack {
            Color(red: 0.075, green: 0.08, blue: 0.10)
            LinearGradient(
                colors: [tint.opacity(0.38), tint.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 40, weight: .regular))
                    .foregroundStyle(.white.opacity(0.20))
            }
        }
    }
}

/// Thin progress strip drawn inside the bottom edge of a thumbnail — zero GeometryReader cost.
struct ProgressStrip: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(Theme.progressTrack)
            .frame(height: 5)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Theme.youtubeRed)
                    .scaleEffect(x: min(1, max(0.02, fraction)), y: 1, anchor: .leading)
            }
            .clipShape(Capsule())
    }
}

struct ArtworkBadge: View {
    let text: String
    var background: Color = .black.opacity(0.74)

    var body: some View {
        Text(text)
            .font(Theme.badge)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

// MARK: - Video Card (bare artwork + system .borderless focus lift, zero glass on content)

/// "Channel · 1.4M views · 2 days ago" on one line. Only the channel names shorten to fit.
struct CaptionLine: View {
    let names: String
    let facts: [String]

    var body: some View {
        let facts = facts.joined(separator: " · ")
        HStack(spacing: 0) {
            Text(names)
            if !facts.isEmpty {
                Text(names.isEmpty ? facts : " · " + facts).layoutPriority(1)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([names, facts].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}

struct VideoCardLabel: View {
    let video: YouTubeVideo
    var progress: WatchProgressRecord? = nil
    var nowPlaying = false
    var watched = false
    /// False on a channel's own page, where every card would repeat the channel's name.
    var showsChannel: Bool = true

    /// Local completions have no resume record. Account completions can still be short of the end.
    var progressFraction: Double? {
        if watched || progress?.isCompleted == true { return 1 }
        guard let fraction = progress?.fraction, fraction > 0.01 else { return nil }
        return fraction
    }

    var body: some View {
        let fraction = progressFraction
        TVCardLabel(size: Theme.videoCardSize, cornerRadius: Theme.cardRadius, spacing: Theme.captionGap) {
            Artwork(
                url: video.thumbnailURL,
                maxPixelSize: ArtworkSize.thumbnail,
                tintHex: video.accentHex,
                placeholderSymbol: "play.rectangle"
            )
            .frame(width: Theme.videoCardSize.width, height: Theme.videoCardSize.height)
            .overlay(alignment: .bottom) {
                if let fraction {
                    ProgressStrip(fraction: fraction)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                        // With a progress record, the caption already describes the watch state.
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Watched")
                        .accessibilityHidden(progress != nil)
                }
            }
        } caption: {
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title)
                    .font(Theme.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)

                CaptionLine(
                    names: showsChannel ? video.channelTitle : "",
                    facts: progress.map { [$0.remainingLabel] } ?? VideoCaption.details(for: video)
                )
                .font(Theme.cardSubtitle)
                .foregroundStyle(Theme.textSecondary)
            }
        }
        .overlay(alignment: .topLeading) {
            if nowPlaying {
                ArtworkBadge(text: "Now Playing").padding(10)
            }
        }
        .overlay(alignment: .topTrailing) {
            Group {
                if video.isLive {
                    ArtworkBadge(text: "LIVE", background: Theme.youtubeRed).accessibilityLabel("Live")
                } else if video.matchesShortFilter {
                    ArtworkBadge(text: "SHORTS", background: Color.black.opacity(0.80)).accessibilityLabel("Short")
                } else if video.durationSeconds > 0 {
                    ArtworkBadge(text: video.durationLabel)
                }
            }
            .padding(10)
            .padding(.bottom, fraction == nil ? 0 : 6)
            .frame(height: Theme.videoCardSize.height, alignment: .bottom)
        }
    }
}

struct PlaylistCardLabel: View {
    let playlist: YouTubePlaylist
    static let captionHeight = TVStyle.cardTitleHeight / 2 + 2 + 28

    var body: some View {
        TVCardLabel(size: Theme.playlistCardSize, cornerRadius: Theme.cardRadius, spacing: Theme.captionGap) {
            Artwork(
                url: playlist.thumbnailURL,
                maxPixelSize: ArtworkSize.thumbnail,
                placeholderSymbol: "music.note.list"
            )
            .frame(width: Theme.playlistCardSize.width, height: Theme.playlistCardSize.height)
        } caption: {
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.title)
                    .font(Theme.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !playlist.channelTitle.isEmpty {
                    Text(playlist.channelTitle)
                        .font(Theme.cardSubtitle)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(minHeight: Self.captionHeight, alignment: .topLeading)
        }
        .overlay(alignment: .topTrailing) {
            ArtworkBadge(text: playlist.itemCount == 1 ? "1 video" : "\(playlist.itemCount) videos")
                .padding(10)
                .frame(height: Theme.playlistCardSize.height, alignment: .bottom)
        }
    }
}

/// A glyph that changes with a setting. It is always laid out as its off state, so the control it
/// is in keeps its size when the setting changes: a crossed eye is 2 pt taller than an eye.
struct SettingGlyph: View {
    let on: String
    let off: String
    let isOn: Bool

    var body: some View {
        Image(systemName: off)
            .opacity(isOn ? 0 : 1)
            .overlay { Image(systemName: on).opacity(isOn ? 1 : 0) }
            .accessibilityHidden(true)
    }
}

// MARK: - Page layout (one rhythm for every browsing page)

/// A browsing page: a vertical scroller whose blocks are `Theme.sectionGap` apart, at the leading
/// safe-area edge. The rail's pill floats over its top-left corner, so the page keeps a safe-area
/// bar's worth of room there, and what scrolls under that bar fades out. Nothing else stays put:
/// a page's own controls, like Home's topics, are its first row and scroll away with it.
struct PageScroll<Backdrop: View, Content: View>: View {
    /// False for a page whose own bar (the search field) already clears the pill. That bar is
    /// outside this scroll view and scrolls with it, so such a page fades itself, bar included,
    /// with `pageTopFade` and the scroll state reported through `scrolled`.
    var clearsPill = true
    var scrolled: Binding<Bool>?
    /// For a page that puts a row back in its place itself (see `PageRowModel.restNextScroll`).
    var rowModel: PageRowModel?
    @ViewBuilder var backdrop: Backdrop
    @ViewBuilder var content: Content

    /// The bottom of the pill's row, from the top of the screen.
    @State private var barBottom: CGFloat = PageTopFade.restingBottom + PageTopFade.lift
    @State private var isScrolled = false
    @State private var ownRows = PageRowModel()
    private var rows: PageRowModel { rowModel ?? ownRows }
    /// The page's lower edge, from the top of the screen.
    @State private var pageBottom: CGFloat = 1080

    /// The bar is `PageTopFade.lift` taller than it looks, and the content starts that far up into
    /// it. A page at rest is where it would be without this, but a row scrolled to the top rests
    /// at least that far below the fade, so the focused card grows without being faded.
    private var contentTop: CGFloat {
        clearsPill ? -PageTopFade.lift : 24
    }

    /// Where a row scrolled to the top rests, from the top of the screen (see `RowRestingPlace`,
    /// and `ScrollViewProxy.scrollTo` with a top anchor). Above it the page fades out, so the row
    /// before, most of all the last line of its caption, does not show there.
    private var rowTop: CGFloat {
        barBottom
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: Theme.sectionGap) {
                content
            }
            .coordinateSpace(.named(PageRowModel.space))
            .environment(\.pageRows, clearsPill ? rows : nil)
            .padding(.top, contentTop)
            .padding(.bottom, Theme.pageBottom)
            .environment(\.pageVisibleFrom, clearsPill ? rowTop - PageTopFade.lift : PageTopFade.restingBottom - PageTopFade.lift)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(alignment: .top) { backdrop.offset(y: clearsPill ? -PageTopFade.lift : 0) }
            .padding(.horizontal, Theme.safeAreaSide)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 1
        } action: { _, nowScrolled in
            isScrolled = nowScrolled
            scrolled?.wrappedValue = nowScrolled
        }
        .focusedRowRestsAtTop(clearsPill ? rows : nil, pageTop: barBottom + contentTop, rowTop: rowTop, pageBottom: pageBottom)
        .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxY }) { pageBottom = $0 }
        .mask {
            PageTopFade(visibleFrom: rowTop - PageTopFade.lift, isOn: clearsPill && isScrolled)
        }
        // The side margins are padding, not the scroll view's safe-area inset. Under an inset
        // SwiftUI gives the focus engine each row's frame one margin to the left of where it is
        // drawn, which put the first column on top of the rail's strip, and Left never moves
        // focus onto something the focused item overlaps.
        .ignoresSafeArea(.container, edges: .horizontal)
        .safeAreaBar(edge: .top, spacing: 0) {
            if clearsPill {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: Theme.pageTop)
                    Color.clear.frame(height: PageTopFade.lift)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .global).maxY
                } action: { bottom in
                    barBottom = bottom
                }
            }
        }
        // The system's own edge effect draws nothing under this bar on tvOS in its soft style, and
        // in its hard style only a dim band that still shows a page title through the pill.
        .scrollEdgeEffectHidden(true, for: .top)
        .background(Theme.canvas.ignoresSafeArea())
    }
}

/// What the system's scroll edge effect does under a bar, for the rail's pill: once the page has
/// scrolled, its content fades out as it passes under the bar and is gone by the time it reaches
/// the pill. At rest nothing is faded, so a page's artwork still reaches the top of the screen.
struct PageTopFade: View {
    /// Where the page's content starts at rest, from the top of the screen. From here down
    /// nothing is faded.
    let visibleFrom: CGFloat
    let isOn: Bool

    /// Where a page's content starts when it has no bar of its own.
    static let restingBottom = Theme.safeAreaTop + Theme.pageTop
    /// A focused card in the first row grows this far up, and must not be faded.
    nonisolated static let lift: CGFloat = 16
    private static let pillBottom = Theme.railPillTop + Theme.railPillHeight
    /// Short enough that the caption of the row above the one at the top of the page, which
    /// ends `Theme.rowGap` above it, is gone.
    private static let length: CGFloat = Theme.rowGap - lift - 4

    var body: some View {
        // Nothing is drawn above `start`, which is never higher than the pill's lower edge, so no
        // line of text shows through or beside the pill.
        let end = max(visibleFrom, Self.pillBottom)
        let start = max(end - Self.length, Self.pillBottom)
        ZStack(alignment: .top) {
            Color.black.opacity(isOn ? 0 : 1)
            VStack(spacing: 0) {
                Color.clear.frame(height: start)
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: end - start)
                Color.black
            }
        }
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.2), value: isOn)
    }
}

extension View {
    /// Fades the view under the rail's pill, for a page that does not get this from `PageScroll`.
    /// Such a page has no room to spare under the pill, so its fade is short.
    func pageTopFade(isOn: Bool) -> some View {
        mask { PageTopFade(visibleFrom: PageTopFade.restingBottom - PageTopFade.lift, isOn: isOn) }
    }
}

private struct PageVisibleFromKey: EnvironmentKey {
    static var defaultValue: CGFloat? { nil }
}

extension EnvironmentValues {
    /// Inside a `PageScroll`: where its content starts at rest, from the top of the screen. Above
    /// this the page fades out under its bar.
    var pageVisibleFrom: CGFloat? {
        get { self[PageVisibleFromKey.self] }
        set { self[PageVisibleFromKey.self] = newValue }
    }
}

private struct PageLineModifier: ViewModifier {
    @Environment(\.pageVisibleFrom) private var visibleFrom

    func body(content: Content) -> some View {
        if let visibleFrom {
            content.visualEffect { line, proxy in
                // Whole while its top is clear of the fade (a few points in do not show), and gone
                // 12 pt later, well before the fade could cut through its letters.
                let top = proxy.frame(in: .global).minY
                return line.opacity(min(1, max(0, (top - (visibleFrom - 16)) / 12)))
            }
        } else {
            content
        }
    }
}

extension View {
    /// For a line of text on a page: it goes under the page's bar as a whole. The page's top fade
    /// suits pictures, but it cuts a line of text in half wherever the page happens to rest.
    func pageLine() -> some View {
        modifier(PageLineModifier())
    }
}

extension PageScroll where Backdrop == EmptyView {
    init(clearsPill: Bool = true, scrolled: Binding<Bool>? = nil, rowModel: PageRowModel? = nil, @ViewBuilder content: () -> Content) {
        self.init(clearsPill: clearsPill, scrolled: scrolled, rowModel: rowModel, backdrop: { EmptyView() }, content: content)
    }
}

// MARK: - A page scrolls only to show the focused row

/// Where a page's rows are: the frames of its grids and headed sections, in the page's own
/// coordinates (see `pageRows()`). Nothing observes it: `RowRestingPlace` reads it when focus moves.
@MainActor
final class PageRowModel {
    nonisolated static let space = "page"
    fileprivate var frames: [UUID: CGRect] = [:]
    /// How far below where rows rest the focused control is, as of the last focus move in the
    /// page: zero for a row the page scrolled to, more for one that already showed below it.
    fileprivate(set) var focusedRowOffset: CGFloat = 0
    /// Kept until focus next moves in the page: the system asks about one scroll more than once.
    fileprivate var scrollToOffset: CGFloat = 0

    /// Makes a `ScrollViewProxy.scrollTo(_:anchor:)` to `.top` that follows at once rest its
    /// target this far below the top, for a page putting a row back where `focusedRowOffset`
    /// said it was.
    func restNextScroll(below offset: CGFloat) {
        scrollToOffset = offset
    }
}

private struct PageRowsKey: EnvironmentKey {
    static var defaultValue: PageRowModel? { nil }
}

extension EnvironmentValues {
    fileprivate var pageRows: PageRowModel? {
        get { self[PageRowsKey.self] }
        set { self[PageRowsKey.self] = newValue }
    }
}

private struct PageRowsModifier: ViewModifier {
    @Environment(\.pageRows) private var rows
    @State private var mark = Mark()

    @MainActor
    private final class Mark {
        let id = UUID()
        var frame: CGRect?
    }

    func body(content: Content) -> some View {
        if let rows {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PageRowModel.space)) } action: { frame in
                    mark.frame = frame
                    rows.frames[mark.id] = frame
                }
                // A page that another page or the player covers disappears and comes back as it
                // was, with no change of geometry to report, and focus returns to it at once.
                .onAppear { if let frame = mark.frame { rows.frames[mark.id] = frame } }
                .onDisappear { rows.frames[mark.id] = nil }
        } else {
            content
        }
    }
}

extension View {
    /// Marks a part of a page that is laid out in rows: a grid, or a headed section. When focus
    /// moves to a control in it that is not whole on screen, the page scrolls that control's row
    /// to where the page's content starts (see `RowRestingPlace`).
    func pageRows() -> some View {
        modifier(PageRowsModifier())
    }

    @ViewBuilder
    fileprivate func focusedRowRestsAtTop(_ rows: PageRowModel?, pageTop: CGFloat, rowTop: CGFloat, pageBottom: CGFloat) -> some View {
        if let rows {
            let rest = RowRestingPlace(rows: rows, pageTop: pageTop, rowTop: rowTop, pageBottom: pageBottom)
            // Only a strip under where rows rest counts as safe for content. The system then asks
            // where to scroll on every focus move, not only when the focused row is near an edge,
            // and the page's last row has the room to rest at the top like every other.
            safeAreaPadding(.bottom, max(0, pageBottom - rowTop - RowRestingPlace.safeStrip))
                #if os(tvOS)
                .scrollTargetBehavior(FocusedRowAtTop(rest: rest))
                #else
                .tvFocusScroll { control, visible in
                    // Unscrolled, the content starts where rows rest, under the page's bar.
                    rest.scrollTarget(
                        for: control.offsetBy(dx: 0, dy: rowTop - pageTop),
                        onScreen: control.offsetBy(dx: 0, dy: -visible.minY),
                        scrolled: visible.minY + rowTop
                    ) - rowTop
                }
                #endif
        } else {
            self
        }
    }
}

/// Scrolls a page only when the control that takes focus is not whole on screen under the page's
/// bar, and then puts its row at the top of the page. A page that fits never scrolls, opening a
/// page does not scroll it, and focus coming back to a control leaves the page where it is.
///
/// Scrolled just far enough to show the focused row and a strip of the next one, a page would cut
/// off the row above under its bar, and where it stopped would depend on which way focus came from.
/// At the top, the rows on screen are whole, and under a bar that is where the first row is when
/// the page opens.
///
/// A section's heading comes with its first row. For a control outside the marked parts of the page
/// (see `pageRows()`), like the buttons in a page's header, the page goes back to where it starts,
/// or to the last row above the control that still shows it whole.
private struct RowRestingPlace {
    let rows: PageRowModel
    /// Where the page's content starts when the page is at rest, from the top of the screen.
    let pageTop: CGFloat
    /// Where a row scrolled to the top rests.
    let rowTop: CGFloat
    /// The page's lower edge.
    let pageBottom: CGFloat
    /// A heading and the gap under it: a section that starts this close above a row comes with it.
    private static let headingReach: CGFloat = 110
    /// The height of the page that stays safe for content.
    static let safeStrip: CGFloat = 120
    private static let slack: CGFloat = 4

    /// How far from rest the page scrolls for a control at `focus` in the page's coordinates, as the
    /// marked parts are.
    @MainActor
    func scrollTarget(for focus: CGRect, onScreen: CGRect, scrolled: CGFloat) -> CGFloat {
        rows.scrollToOffset = 0
        let target = isWhole(onScreen) ? scrolled : restingTarget(for: focus)
        rows.focusedRowOffset = pageTop + focus.minY - target - rowTop
        return target
    }

    /// Whether a control shows whole under the page's bar. Nothing is faded from `lift` above
    /// where rows rest, which is where a page with no bar of its own starts. The second of two
    /// rows ends at the page's lower edge to the point, so a few points over still count.
    private func isWhole(_ onScreen: CGRect) -> Bool {
        onScreen.minY >= rowTop - PageTopFade.lift - Self.slack && onScreen.maxY <= pageBottom + Self.slack
    }

    /// The scroll target that puts the focused control's row at the top of the page.
    @MainActor
    private func restingTarget(for focus: CGRect) -> CGFloat {
        let frames = rows.frames.values
        // Scrolled this far, the page shows what is at `top` where rows rest.
        func scroll(to top: CGFloat) -> CGFloat { max(0, top - (rowTop - pageTop)) }
        // With its heading, when it is the first row under one.
        func withHeading(_ top: CGFloat) -> CGFloat {
            frames.map(\.minY).filter { $0 < top && top - $0 <= Self.headingReach }.min() ?? top
        }
        if frames.contains(where: { $0.minY <= focus.midY && focus.midY <= $0.maxY }) {
            return scroll(to: withHeading(focus.minY))
        }
        let rests = [0] + frames.map { scroll(to: withHeading($0.minY)) }
        let shows = rests.filter { $0 <= scroll(to: focus.minY) && pageTop + focus.maxY - $0 <= pageBottom }
        return shows.max() ?? scroll(to: focus.minY)
    }
}

#if os(tvOS)
/// The system asks for the scroll target each time focus moves inside the page (see
/// `focusedRowRestsAtTop`).
private struct FocusedRowAtTop: ScrollTargetBehavior {
    let rest: RowRestingPlace

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard context.axes == .vertical else { return }
        // `ScrollViewProxy.scrollTo` names its own target, with an anchor.
        guard target.anchor == nil else {
            if target.anchor == .top { target.rect.origin.y -= MainActor.assumeIsolated { rest.rows.scrollToOffset } }
            return
        }
        let scrolled = context.originalTarget.rect.origin.y
        let width = context.contentSize.width
        let top = MainActor.assumeIsolated { scrollTarget(scrolled: scrolled, contentWidth: width) }
        if let top { target.rect.origin.y = top }
    }

    /// How far to scroll from rest: the scroll target's origin.
    @MainActor
    private func scrollTarget(scrolled: CGFloat, contentWidth: CGFloat) -> CGFloat? {
        guard let onScreen = Self.focusedFrame() else { return nil }
        // In the page's coordinates, as the marked parts are.
        let focus = onScreen.offsetBy(dx: -Theme.safeAreaSide, dy: scrolled - rest.pageTop)
        // Focus is somewhere else while this page is covered: on the player as it closes, say.
        // A card cut off by the screen's left or right edge is the page's own: focus reaches it
        // as its shelf scrolls sideways, and the page stays where it is, as for any control that
        // shows whole from top to bottom. Left to the system, the page would scroll the card up
        // into the strip `focusedRowRestsAtTop` leaves it.
        guard focus.width < contentWidth else { return nil }
        return rest.scrollTarget(for: focus, onScreen: onScreen, scrolled: scrolled)
    }

    /// The focused control's frame on screen. The system has already moved focus when it asks for
    /// the scroll target, while SwiftUI's focus state has not been updated yet.
    @MainActor
    private static func focusedFrame() -> CGRect? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
              let item = UIFocusSystem.focusSystem(for: window)?.focusedItem else { return nil }
        if let view = item as? UIView { return view.convert(view.bounds, to: nil) }
        guard let container = item.parentFocusEnvironment?.focusItemContainer else { return nil }
        return container.coordinateSpace.convert(item.frame, to: window.coordinateSpace)
    }
}
#endif

// MARK: - Returning from the rail

private struct PageFocusKey: EnvironmentKey {
    static var defaultValue: FocusState<String?>.Binding? { nil }
}

extension EnvironmentValues {
    /// The shell's focus state, which page controls that focus can be sent to are bound to by
    /// identifier (see `PageFocusModel`).
    var pageFocus: FocusState<String?>.Binding? {
        get { self[PageFocusKey.self] }
        set { self[PageFocusKey.self] = newValue }
    }
}

/// Which page control has focus and which one focus returns to from the rail.
///
/// Page controls do not all share the shell's focus state. When every control on a page was bound
/// to one shared state with `.tvFocused(_:equals:)`, SwiftUI updated all of them each time focus
/// moved, and in a long feed a press took two to three frames. Only the controls focus can be sent
/// to share it: those under `pageEntryFocus` or `sharesPageFocus()`, the one focus returns to from
/// the rail, and one a page asked to focus. Each of the others has its own focus state and reports here, which updates
/// no view: only `returnFocus` and `requested` are observed by page controls, and they change when
/// focus leaves the page or comes back to it. Only the shell reads `backLeavesFrom`.
@MainActor @Observable
final class PageFocusModel {
    /// The control focus returns to from the rail: the last one that had focus before the rail
    /// opened. It is kept until focus has moved on from it, so it never changes focus state while
    /// it has focus.
    private(set) var returnFocus: String?
    /// A control a page is about to focus, kept, like `returnFocus`, until focus moves on from it.
    private(set) var requested: String?
    /// Bumped when Back on the rail returns focus to `returnFocus`. A pushed settings list, whose
    /// rows do not take focus through the shell's focus state, focuses it through its own.
    private(set) var returnRequests = 0
    /// Set when Back closed a rail that Back opened, to the control focus went back to. Until
    /// focus moves on from it, Back at the page's root leaves the app rather than opening the rail
    /// again, so repeated Back reaches the exit and never cycles between page and rail.
    private(set) var backLeavesFrom: String?
    /// The page control that has focus.
    @ObservationIgnored private(set) var focused: String?
    @ObservationIgnored private var last: String?
    @ObservationIgnored var railHasFocus = false
    /// Run once, the next time a page control takes focus. The shell uses it to learn that the
    /// page has focus, at launch and after the player a link opened has closed.
    @ObservationIgnored var onNextFocus: (() -> Void)?

    func didFocus(_ id: String) {
        focused = id
        last = id
        if returnFocus != nil, returnFocus != id { returnFocus = nil }
        if requested != nil, requested != id { requested = nil }
        if backLeavesFrom != nil, backLeavesFrom != id { backLeavesFrom = nil }
        if let onNextFocus {
            self.onNextFocus = nil
            onNextFocus()
        }
    }

    func didBlur(_ id: String) {
        if backLeavesFrom == id, !railHasFocus { backLeavesFrom = nil }
        guard focused == id else { return }
        focused = nil
        // Focus left for the rail (remember where from) or for something the page did not name,
        // such as the search keyboard (then there is nothing to return to).
        Task { @MainActor in
            if focused == nil, !railHasFocus { last = nil }
        }
    }

    func railOpened() {
        returnFocus = last
        if backLeavesFrom != nil { backLeavesFrom = nil }
    }

    func backWillLeave(from id: String?) {
        if backLeavesFrom != id { backLeavesFrom = id }
    }

    func requestReturn() {
        returnRequests += 1
    }

    /// The control focus was to return to is no longer on the page.
    func forgetReturn() {
        returnFocus = nil
        requested = nil
        last = nil
        backLeavesFrom = nil
    }

    /// Binds the page control named `id` to the shell's focus state, so the page can then focus it
    /// through `pageFocus`, in the update that shows it at the latest.
    func request(_ id: String) {
        requested = id
    }

    /// The control named `gone` is leaving the page while the rail may be open from it: the rail
    /// then returns focus to `id` instead of to a control that is no longer there.
    func returnInstead(of gone: String, to id: String) {
        if last == gone { last = id }
        if returnFocus == gone { returnFocus = id }
    }

    func reset() {
        returnFocus = nil
        requested = nil
        last = nil
        backLeavesFrom = nil
    }

    /// Whether the control named `id` is bound to the shell's focus state.
    fileprivate func shares(_ id: String) -> Bool {
        returnFocus == id || requested == id
    }
}

private struct PageFocusModelKey: EnvironmentKey {
    static var defaultValue: PageFocusModel? { nil }
}

private struct SharesPageFocusKey: EnvironmentKey {
    static var defaultValue: Bool { false }
}

extension EnvironmentValues {
    var pageFocusModel: PageFocusModel? {
        get { self[PageFocusModelKey.self] }
        set { self[PageFocusModelKey.self] = newValue }
    }

    /// True under `pageEntryFocus` or `sharesPageFocus()`, whose controls are all bound to the
    /// shell's focus state.
    fileprivate var sharesPageFocus: Bool {
        get { self[SharesPageFocusKey.self] }
        set { self[SharesPageFocusKey.self] = newValue }
    }
}

private struct PageListFocusKey: EnvironmentKey {
    static var defaultValue: FocusState<String?>.Binding? { nil }
}

extension EnvironmentValues {
    /// Under `listReturnsFocus()`: the list's own focus state, which its page items are bound to.
    fileprivate var pageListFocus: FocusState<String?>.Binding? {
        get { self[PageListFocusKey.self] }
        set { self[PageListFocusKey.self] = newValue }
    }
}

/// A pushed system list's rows take focus only through a focus state of the list's own, not the
/// shell's: Back on the rail returns to the row through this one.
private struct ListReturnsFocusModifier: ViewModifier {
    @FocusState private var row: String?
    @Environment(\.pageFocusModel) private var model

    func body(content: Content) -> some View {
        content
            .environment(\.pageListFocus, $row)
            .onChange(of: model?.returnRequests) { _, _ in
                if let id = model?.returnFocus { row = id }
            }
    }
}

/// The control a section's root offers in place of one the shell cannot focus, such as the search
/// keyboard: Back on a rail opened from there goes to it.
struct PageFallbackFocusKey: PreferenceKey {
    static var defaultValue: String? { nil }
    static func reduce(value: inout String?, nextValue: () -> String?) {
        value = value ?? nextValue()
    }
}

private struct PageReturnFocusKey: EnvironmentKey {
    static var defaultValue: String? { nil }
}

extension EnvironmentValues {
    /// While the rail has focus: the page control focus left from, if the shell remembers one.
    var pageReturnFocus: String? {
        get { self[PageReturnFocusKey.self] }
        set { self[PageReturnFocusKey.self] = newValue }
    }
}

/// How a page pushed onto a tab's stack tells the shell it is showing. The rail is outside the
/// stack, so without this Back on the rail leaves the app even from a pushed page.
struct PushedPageRegistrar {
    let show: (UUID, Bool) -> Void
    let hide: (UUID) -> Void
}

private struct PushedPageRegistrarKey: EnvironmentKey {
    static var defaultValue: PushedPageRegistrar? { nil }
}

/// Finds a video's channel when its card names one without the channel's ID.
private struct ChannelResolverKey: EnvironmentKey {
    static var defaultValue: (@MainActor (YouTubeVideo) async -> YouTubeChannel?)? { nil }
}

extension EnvironmentValues {
    @Entry var videoCardState: AppState? = nil
    /// On the Mac: the page item focus enters at.
    @Entry var pageEntry: String? = nil
    @Entry var preparesFocusedCards = true

    var channelResolver: (@MainActor (YouTubeVideo) async -> YouTubeChannel?)? {
        get { self[ChannelResolverKey.self] }
        set { self[ChannelResolverKey.self] = newValue }
    }

    var pushedPageRegistrar: PushedPageRegistrar? {
        get { self[PushedPageRegistrarKey.self] }
        set { self[PushedPageRegistrarKey.self] = newValue }
    }
}

private struct PushedPageReporter: ViewModifier {
    @Environment(\.pushedPageRegistrar) private var registrar
    @State private var id = UUID()
    let isSettings: Bool

    func body(content: Content) -> some View {
        content
            // On tvOS a page covered by another disappears, and appears again when that one is popped.
            .onAppear { registrar?.show(id, isSettings) }
            .onDisappear { registrar?.hide(id) }
    }
}

extension View {
    /// For a page that is pushed onto a tab's stack, never a tab's own page: tells the shell it
    /// is showing.
    func reportsPushedPage(isSettings: Bool = false) -> some View {
        modifier(PushedPageReporter(isSettings: isSettings))
    }

    /// For what a page shows while it has no controls yet, such as a loading placeholder: it holds
    /// focus, so focus does not leave the page for the rail, and Back still pops the page. When the
    /// placeholder goes, focus moves to what replaced it.
    func holdsPageFocus(_ id: String, isFocused: Binding<Bool>? = nil) -> some View {
        modifier(PlaceholderFocus(id: id, reports: isFocused))
    }
}

/// A placeholder that has focus is lit a little, so the viewer can see where focus is while the
/// page loads. It does not lift as a card does: there is nothing to select yet.
private struct PlaceholderFocus: ViewModifier {
    let id: String
    /// Told when focus comes and goes, for a page that passes it on to what replaces the
    /// placeholder. A placeholder removed with focus reports no change, so this stays true.
    let reports: Binding<Bool>?
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        // The shapes are white at a few percent, which brightness leaves as it is: they are drawn
        // a second time over themselves, with a soft glow.
        content
            .overlay { content.opacity(isFocused ? 1 : 0) }
            .shadow(color: .white.opacity(isFocused ? 0.16 : 0), radius: 14)
            .animation(.easeOut(duration: 0.18), value: isFocused)
            .accessibilityElement(children: .ignore)
            .tvFocusable()
            .tvFocused($isFocused)
            .onChange(of: isFocused) { _, now in reports?.wrappedValue = now }
            .pageItem(id)
    }
}

private struct RailHasFocusKey: EnvironmentKey {
    static var defaultValue: Bool { false }
}

extension EnvironmentValues {
    /// True while focus is on the rail, as it is when a tab's page first appears after the tab
    /// was selected there.
    var railHasFocus: Bool {
        get { self[RailHasFocusKey.self] }
        set { self[RailHasFocusKey.self] = newValue }
    }
}

private struct RailEntersPageAtTopKey: EnvironmentKey {
    static var defaultValue: Bool { false }
}

extension EnvironmentValues {
    /// True while the rail has focus and the page has no control for focus to return to. Right
    /// then enters the page at its top. Search needs to know: Right from a rail row moves to a
    /// control level with that row before it considers the page's first one, and the keyboard,
    /// which is the system's and cannot be named as the page's entry, is level with few rows.
    var railEntersPageAtTop: Bool {
        get { self[RailEntersPageAtTopKey.self] }
        set { self[RailEntersPageAtTopKey.self] = newValue }
    }
}

private struct PageItemModifier: ViewModifier {
    let id: String
    let identifier: String
    @Environment(\.pageFocus) private var pageFocus
    @Environment(\.pageFocusModel) private var model
    @Environment(\.sharesPageFocus) private var sharesAll
    @Environment(\.pageListFocus) private var listFocus
    @Environment(\.pageEntry) private var entry
    /// The focus state of a control that does not share the shell's.
    @FocusState private var ownFocus: String?

    func body(content: Content) -> some View {
        if let pageFocus, let model {
            content
                .modifier(ListFocusModifier(focus: listFocus, id: id))
                .tvFocused(sharesAll || model.shares(id) ? pageFocus : $ownFocus, equals: id)
                .onChange(of: ownFocus) { old, new in
                    if old == id { model.didBlur(id) }
                    if new == id { model.didFocus(id) }
                }
                // A control removed with focus, such as a loading placeholder, reports no change.
                .onDisappear { if ownFocus == id { model.didBlur(id) } }
                .tvSectionEntry(entry == id)
                .accessibilityIdentifier(identifier)
        } else {
            content.accessibilityIdentifier(identifier)
        }
    }
}

/// Binds a page item to its pushed list's own focus state, under `listReturnsFocus()`.
private struct ListFocusModifier: ViewModifier {
    let focus: FocusState<String?>.Binding?
    let id: String

    func body(content: Content) -> some View {
        if let focus {
            content.tvFocused(focus, equals: id)
        } else {
            content
        }
    }
}

private struct PageEntryFocusModifier: ViewModifier {
    let id: String
    @Environment(\.pageFocus) private var pageFocus
    @Environment(\.pageReturnFocus) private var returnFocus

    func body(content: Content) -> some View {
        if let pageFocus {
            // Right from the rail can enter this view and the page at once, and then this view's
            // choice is the one that counts, so from the rail it is the shell's: the control focus
            // left from, wherever in the page that is.
            content
                .environment(\.sharesPageFocus, true)
                .environment(\.pageEntry, returnFocus ?? id)
                .systemDefaultFocus(pageFocus, returnFocus ?? id, priority: .userInitiated)
        } else {
            content
        }
    }
}

extension View {
    /// Names a focusable control of a page: its accessibility identifier, and the name the shell
    /// remembers it by when focus leaves for the rail.
    func pageItem(_ id: String) -> some View {
        modifier(PageItemModifier(id: id, identifier: id))
    }

    /// The same, for a control whose accessibility identifier changes with what it does: the shell
    /// remembers it by the name that stays.
    func pageItem(_ id: String, identifier: String) -> some View {
        modifier(PageItemModifier(id: id, identifier: identifier))
    }

    /// Makes the page item named `id` the one focus lands on when the remote moves it into this
    /// view from outside, as a tab bar is entered at its selected tab, not at the nearest one.
    func pageEntryFocus(_ id: String) -> some View {
        modifier(PageEntryFocusModifier(id: id))
    }

    /// For a system list on a pushed page: Back on the rail returns to the row focus left from.
    func listReturnsFocus() -> some View {
        modifier(ListReturnsFocusModifier())
    }

    /// Binds every page item in this view to the shell's focus state, as all of them were before
    /// `PageFocusModel`. For short lists only (see there).
    func sharesPageFocus() -> some View {
        environment(\.sharesPageFocus, true)
    }
}

/// The name of a pushed page. A tab's own page has none: the rail's pill names it.
struct PageTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(Theme.pageTitle)
            .foregroundStyle(.white)
            .lineLimit(2)
            .accessibilityAddTraits(.isHeader)
            .pageLine()
    }
}

/// Keep a grid's first row the same distance from its title as a TVShelf.
struct PageSection<Content: View>: View {
    let title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: TVStyle.shelfHeaderHeight - TVStyle.shelfTitleHeight) {
            if let title {
                Text(title)
                    .font(Theme.shelfTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(height: TVStyle.shelfTitleHeight)
                    .accessibilityAddTraits(.isHeader)
                    .pageLine()
            }
            content
        }
        .pageRows()
    }
}

/// PageScroll already insets the page. Shared shelves supply their own margins.
struct PageShelf<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        TVShelf(title) { content }
            .padding(.horizontal, -TVStyle.edge)
            .pageRows()
    }
}

extension View {
    /// For a horizontal scroller in a page: it spans the screen, keeping the page's margins as its
    /// own, so a row longer than the screen loads and shows the item past the trailing margin, and
    /// it is not clipped, so the focused item can grow.
    func pageRowScroll() -> some View {
        contentMargins(.horizontal, Theme.safeAreaSide, for: .scrollContent)
            .scrollClipDisabled()
            .padding(.horizontal, -Theme.safeAreaSide)
    }
}

/// tvOS's glass button. macOS's own one is a small control with a pointer's focus ring.
struct ChapterButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        #if os(tvOS)
        content.buttonStyle(.glass)
        #else
        content.tvButtonStyle(Glass())
        #endif
    }

    #if os(macOS)
    private struct Glass: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { StyledBody(label: configuration.label) }

        private struct StyledBody<Label: View>: View {
            let label: Label
            @TVControlFocus private var isFocused

            var body: some View {
                let shape = RoundedRectangle(cornerRadius: 33, style: .continuous)
                label
                    .foregroundStyle(isFocused ? .black : .white)
                    .padding(.horizontal, 30)
                    .frame(height: 89)
                    .tvGlass(in: shape, isShown: !isFocused)
                    .background(shape.fill(.white.opacity(isFocused ? 0.75 : 0)))
                    .scaleEffect(isFocused ? 1.08 : 1)
                    .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 14, y: 8)
                    .animation(TVStyle.focusSpring, value: isFocused)
            }
        }
    }
    #endif
}

/// A one-line note inside a section. Its action, when it has one, comes first, at the leading edge
/// in line with the rows above and below, so Up and Down reach it.
struct SectionMessage: View {
    let text: String
    var actionTitle: String = "Try Again"
    var actionIdentifier: String = "retry"
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 28) {
            if let action {
                Button(actionTitle, action: action)
                    .tvButtonStyle(TVPillButtonStyle())
                    .pageItem(actionIdentifier)
            }
            Text(text)
                .font(Theme.message)
                .foregroundStyle(Theme.textSecondary)
        }
        .tvFocusRow()
    }
}

/// A row of channels: round avatars with the name underneath, focused by the system lift like
/// every other piece of content (glass is kept for navigation and controls).
struct ChannelShelf: View {
    var title = "Channels"
    let channels: [YouTubeChannel]
    let idPrefix: String
    let onSelect: (YouTubeChannel) -> Void

    static let avatarSize: CGFloat = 140
    static let itemWidth: CGFloat = 200
    /// The avatar to its name. The system lifts the small round avatar further than a card: it
    /// grows 22 pt down, so it needs more room than `Theme.captionGap` to stay clear of the name.
    static let captionGap: CGFloat = 24

    var body: some View {
        PageShelf(title: title) {
            ForEach(channels) { channel in
                Button {
                    onSelect(channel)
                } label: {
                    TVCardLabel(size: CGSize(width: Self.avatarSize, height: Self.avatarSize),
                                cornerRadius: Self.avatarSize / 2, alignment: .center,
                                captionWidth: Self.itemWidth, spacing: Self.captionGap) {
                        Artwork(
                            url: channel.avatarURL(pixels: Int(ArtworkSize.avatar)),
                            maxPixelSize: ArtworkSize.avatar,
                            placeholderSymbol: "person.fill"
                        )
                        .frame(width: Self.avatarSize, height: Self.avatarSize)
                        .clipShape(Circle())
                    } caption: {
                        VStack(spacing: 2) {
                            Text(channel.title)
                                .font(Theme.cardSubtitle.weight(.medium))
                                .foregroundStyle(.white)
                            // The line keeps its height when there is nothing to say, and is
                            // then no part of what VoiceOver reads.
                            Text(channel.subscriberLabel.isEmpty ? " " : channel.subscriberLabel)
                                .font(.tv(.caption2))
                                .foregroundStyle(Theme.textSecondary)
                                .accessibilityHidden(channel.subscriberLabel.isEmpty)
                        }
                        .lineLimit(1)
                    }
                }
                .tvButtonStyle(.borderless)
                // The system's focus highlight takes its outline from the button, not the art.
                .buttonBorderShape(.circle)
                .pageItem("\(idPrefix)\(channel.id)")
            }
        }
    }
}

/// Where a row of channels will be, while they load: the same height, so the rows under it do
/// not move when the channels arrive.
struct ChannelShelfSkeleton: View {
    var title = "Channels"
    var count: Int = 6

    var body: some View {
        PageShelf(title: title) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(spacing: ChannelShelf.captionGap) {
                    Circle()
                        .fill(Theme.surface)
                        .frame(width: ChannelShelf.avatarSize, height: ChannelShelf.avatarSize)
                    // The two lines of a channel's name and subscribers, for their height.
                    VStack(spacing: 2) {
                        Text(" ").font(Theme.cardSubtitle.weight(.medium))
                        Text(" ").font(.tv(.caption2))
                    }
                    .lineLimit(1)
                }
                .frame(width: ChannelShelf.itemWidth)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Artwork across the top of a page, from screen edge to screen edge and under the rail's pill, so
/// the page leads with its picture and the glass over it has something to show. It darkens towards
/// the leading edge and the bottom, where the page's title sits, fades into the canvas, and scrolls
/// with the page.
struct PageBackdrop: View {
    let url: String?
    var tintHex: String? = nil
    var height: CGFloat = 700
    /// Thumbnails are small for a TV; softened they read as a backdrop.
    var blurRadius: CGFloat = 4

    var body: some View {
        Artwork(url: url, maxPixelSize: ArtworkSize.backdrop, tintHex: tintHex, placeholderSymbol: nil)
            .blur(radius: blurRadius, opaque: blurRadius > 0)
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: Theme.canvas.opacity(0.72), location: 0.0),
                        .init(color: Theme.canvas.opacity(0.20), location: 0.65),
                        .init(color: Theme.canvas.opacity(0.0), location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: Theme.canvas.opacity(0.20), location: 0.0),
                        .init(color: Theme.canvas.opacity(0.30), location: 0.40),
                        .init(color: Theme.canvas.opacity(0.86), location: 0.80),
                        .init(color: Theme.canvas, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(height: height)
            .clipped()
            .padding(.horizontal, -Theme.safeAreaSide)
            .padding(.top, -(Theme.safeAreaTop + Theme.pageTop))
            .accessibilityHidden(true)
    }
}

/// What a viewer is told when something fails to load.
enum LoadFailure {
    static func message(_ what: String) -> String {
        "Couldn’t load \(what). Check your connection and try again."
    }
}

// MARK: - Shelf Skeleton (the size of one row of cards)

struct ShelfSkeleton: View {
    var captionHeight = TVStyle.cardTitleHeight + 2 + 28
    var bottomInset: CGFloat = 0

    var body: some View {
        // PageSection already draws the heading.
        TVShelfSkeleton(size: TVStyle.thumbSize, count: 4,
                        captionHeight: Theme.captionGap + captionHeight + bottomInset)
            .padding(.top, -TVStyle.shelfHeaderHeight)
            .clipped()
            .padding(.horizontal, -TVStyle.edge)
            .accessibilityHidden(true)
    }
}

// MARK: - Page-level empty and failed states

/// Stands in for a page's videos when there are none or they failed to load. Shelves inside a page
/// that has other content keep their one-line messages.
struct PageUnavailableView: View {
    let title: String
    let symbol: String
    let message: String
    var retryIdentifier: String = "retry"
    var onRetry: (() -> Void)? = nil
    @FocusState private var retryFocused: Bool
    /// True where the page has other controls above this one: Try Again is what the viewer came for.
    var focusesRetry: Bool = false

    /// A page with nothing to show. With `onRetry` it offers to load again, which also gives the
    /// page something to focus: a pushed page needs that, or focus leaves it for the rail.
    static func empty(
        _ reason: String,
        retryIdentifier: String = "retry",
        onRetry: (() -> Void)? = nil
    ) -> PageUnavailableView {
        PageUnavailableView(
            title: "No Videos",
            symbol: "play.rectangle.on.rectangle",
            message: reason,
            retryIdentifier: retryIdentifier,
            onRetry: onRetry
        )
    }

    static func failed(
        _ message: String,
        retryIdentifier: String = "retry",
        focusesRetry: Bool = false,
        onRetry: @escaping () -> Void
    ) -> PageUnavailableView {
        PageUnavailableView(
            title: "Unable to Load",
            symbol: "exclamationmark.triangle",
            message: message,
            retryIdentifier: retryIdentifier,
            onRetry: onRetry,
            focusesRetry: focusesRetry
        )
    }

    var body: some View {
        VStack(spacing: 36) {
            TVStateMessage(symbol: symbol, title: title, message: message)
            if let onRetry {
                Button("Try Again", action: onRetry)
                    .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                    .tvFocused($retryFocused)
                    .pageItem(retryIdentifier)
            }
        }
        .frame(maxWidth: .infinity)
        .tvFocusSection()
        .onAppear {
            if focusesRetry { retryFocused = true }
        }
    }
}

// MARK: - Video Card Button (Select plays; long-press offers Play, Details, Open Channel)

struct VideoCardButton: View {
    let video: YouTubeVideo
    let progress: WatchProgressRecord?
    let onSelect: (YouTubeVideo) -> Void
    let onPlayImmediate: (YouTubeVideo) -> Void
    var onOpenDetails: ((YouTubeVideo) -> Void)? = nil
    /// Nil on surfaces that already show this video's channel.
    var onOpenChannel: ((YouTubeChannel) -> Void)? = nil
    var showsChannel: Bool = true
    var isRecommendation = false
    var onFocus: ((YouTubeVideo) -> Void)? = nil

    @Environment(\.channelResolver) private var resolveChannel
    @Environment(\.videoCardState) private var state
    @Environment(\.preparesFocusedCards) private var preparesFocusedCards
    @FocusState private var isFocused: Bool
    /// Restore focus before navigating or removing a card. Otherwise the closing
    /// menu can return focus to a card which no longer exists.
    @State private var pendingAction: (() -> Void)?
    @State private var pendingSince = Date.distantPast
    /// Counts focus leaving the card, so a channel lookup that ends after the viewer moved on
    /// opens nothing.
    @State private var focusLeaves = 0

    private func afterMenu(_ action: @escaping () -> Void) {
        if isFocused {
            action()
        } else {
            pendingSince = Date()
            pendingAction = action
        }
    }

    /// Feedback and the grid know the video as the feed gave it, so only what is shown is filled in.
    private var shown: YouTubeVideo { state?.numbers.filled(video) ?? video }

    private var menuActions: [TVMenuAction] {
        let shown = shown
        var actions = [TVMenuAction(title: "Play", systemImage: "play.fill") { onPlayImmediate(video) }]
        if let onOpenDetails {
            actions.append(TVMenuAction(title: "Details", systemImage: "info.circle") {
                afterMenu { onOpenDetails(shown) }
            })
        }
        if let onOpenChannel, video.channel != nil || (resolveChannel != nil && !video.channelTitle.isEmpty) {
            actions.append(TVMenuAction(title: "Open Channel", systemImage: "person.crop.circle") {
                if let channel = video.channel {
                    afterMenu { onOpenChannel(channel) }
                } else {
                    // The lookup starts while the menu closes and the page opens once it ends,
                    // if focus is still on this card.
                    let lookup = Task { await resolveChannel?(video) }
                    afterMenu {
                        let leaves = focusLeaves
                        Task {
                            if let channel = await lookup.value, focusLeaves == leaves { onOpenChannel(channel) }
                        }
                    }
                }
            })
        }
        if let state {
            let offered = state.videoActions(for: video, recommended: isRecommendation)
            if offered.canMarkWatched {
                actions.append(TVMenuAction(
                    title: "Mark watched", systemImage: "checkmark.circle",
                    accessibilityHint: "Marks this video as watched on this device only."
                ) { afterMenu { Task { await state.markWatched(offered) } } })
            }
            if offered.canMarkNotInterested {
                actions.append(TVMenuAction(title: "Not interested", systemImage: "minus.circle") {
                    afterMenu { Task { await state.markNotInterested(offered) } }
                })
            }
        }
        return actions
    }

    var body: some View {
        let shown = shown
        Button {
            onSelect(video)
        } label: {
            VideoCardLabel(video: shown, progress: progress, watched: state?.completedVideoIDs.contains(video.id) == true,
                           showsChannel: showsChannel)
        }
        .tvButtonStyle(.borderless)
        .tvFocused($isFocused)
        .task(id: isFocused && preparesFocusedCards && shown.durationSeconds > 0 ? video.id : nil) {
            guard isFocused, preparesFocusedCards else { return }
            await state?.prepareAfterDwell(shown)
        }
        .tvPlayPauseCommand {
            onPlayImmediate(video)
        }
        .tvContextMenu { menuActions }
        .onChange(of: isFocused) { _, focused in
            guard focused else {
                focusLeaves += 1
                return
            }
            onFocus?(video)
            if let action = pendingAction {
                pendingAction = nil
                if Date().timeIntervalSince(pendingSince) < 2 { action() }
            }
        }
    }
}

// MARK: - Video shelf and row-grouped grid (no LazyVGrid incomplete-row focus traps)

struct VideoShelfRow: View {
    let shelfID: String
    let title: String
    let state: ShelfLoadState<YouTubeVideo>
    let progressLookup: (String) -> WatchProgressRecord?
    let onSelect: (YouTubeVideo) -> Void
    let onPlayImmediate: (YouTubeVideo) -> Void
    var onOpenDetails: ((YouTubeVideo) -> Void)? = nil
    var onOpenChannel: ((YouTubeChannel) -> Void)? = nil
    let onRetry: () -> Void

    var body: some View {
        switch state {
        case .pending:
            PageSection(title: title) {
                ShelfSkeleton(bottomInset: TVStyle.shelfBottomInset)
                    .holdsPageFocus("card_\(shelfID)_loading")
                    .accessibilityLabel("Loading \(title)")
            }
        case .loaded(let videos):
            PageShelf(title: title) {
                ForEach(videos.map { ShelfVideoEntry(shelfID: shelfID, video: $0) }) { entry in
                    VideoCardButton(
                        video: entry.video,
                        progress: progressLookup(entry.video.id),
                        onSelect: onSelect,
                        onPlayImmediate: onPlayImmediate,
                        onOpenDetails: onOpenDetails,
                        onOpenChannel: onOpenChannel
                    )
                    .pageItem("card_\(shelfID)_\(entry.video.id)")
                }
            }
        case .empty(let reason):
            PageSection(title: title) { SectionMessage(text: reason) }
        case .failed(let message, _):
            PageSection(title: title) {
                SectionMessage(text: message, actionIdentifier: "retry_\(shelfID)", action: onRetry)
            }
        }
    }
}

/// The shell restores focus by video ID; TVFocusGrid scrolls by the first entry in each row.
struct RowGroupedVideoGrid: View {
    let gridID: String
    let videos: [YouTubeVideo]
    let progressLookup: (String) -> WatchProgressRecord?
    let onSelect: (YouTubeVideo) -> Void
    let onPlayImmediate: (YouTubeVideo) -> Void
    var onOpenDetails: ((YouTubeVideo) -> Void)? = nil
    var onOpenChannel: ((YouTubeChannel) -> Void)? = nil
    var showsChannel: Bool = true
    var isRecommendation = false
    var onFocus: ((YouTubeVideo) -> Void)? = nil

    /// The name of a video's card as a page item, for moving focus to it.
    static func itemID(gridID: String, videoID: String) -> String {
        "grid_\(gridID)_\(videoID)"
    }

    static let defaultColumns = 4

    static func rowID(gridID: String, videos: [YouTubeVideo], videoIndex: Int) -> String {
        ShelfVideoEntry(shelfID: gridID, video: videos[videoIndex - videoIndex % defaultColumns]).id
    }

    var body: some View {
        TVFocusGrid(videos.map { ShelfVideoEntry(shelfID: gridID, video: $0) }, columns: Self.defaultColumns) { entry in
            VideoCardButton(
                video: entry.video,
                progress: progressLookup(entry.video.id),
                onSelect: onSelect,
                onPlayImmediate: onPlayImmediate,
                onOpenDetails: onOpenDetails,
                onOpenChannel: onOpenChannel,
                showsChannel: showsChannel,
                isRecommendation: isRecommendation,
                onFocus: onFocus
            )
            .pageItem(Self.itemID(gridID: gridID, videoID: entry.video.id))
        }
        .padding(.horizontal, -TVStyle.edge)
        .pageRows()
    }
}

// MARK: - Color Hex Helper

extension Color {
    init?(hex: String?) {
        guard let hex else { return nil }
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard clean.count == 6, let value = UInt64(clean, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

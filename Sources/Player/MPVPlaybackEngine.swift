import AVFoundation
import CoreMedia
import Foundation
import MediaPlayer
import QuartzCore
import TVPlayerKit
#if os(macOS)
import TVPlayerSound
#endif
import VideoToolbox

#if canImport(Libmpv)
import Libmpv
#else
import MPVKit
#endif

/// Weak indirection for libmpv's C wakeup callback. The callback can run on a libmpv thread and
/// must never dereference a deallocated Swift object.
private final class MPVWakeupBox: @unchecked Sendable {
    weak var engine: MPVPlaybackEngine?

    init(_ engine: MPVPlaybackEngine) {
        self.engine = engine
    }
}

private func mpvWakeupCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<MPVWakeupBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            box.engine?.drainEvents()
        }
    }
}

/// One language of a video's audio that YouTube serves as its own file, beside a video-only stream.
public struct MPVSeparateAudio: Equatable, Sendable {
    public let id: String
    public let url: URL
    /// YouTube's label, since a dubbed file may carry the original language in its container.
    public let label: String
    public let languageCode: String?
    /// In LUFS, as YouTube measured it.
    var loudness: Double?
}

/// libmpv playback backend for VP9/AV1 and adaptive HLS on Apple TV.
///
/// The important Apple TV path is `vo=gpu-next` through Vulkan/MoltenVK with VideoToolbox
/// hardware decode. VP9 is registered with VideoToolbox before mpv is created, and the renderer
/// is allowed to pass through the stream's HDR colorspace rather than forcing an 8-bit output.
@MainActor
public final class MPVPlaybackEngine: PlaybackEngine {
    public private(set) var snapshot = PlaybackSnapshot()
    public var onSnapshotChange: ((PlaybackSnapshot) -> Void)?
    public var onFirstFrame: ((Int) -> Void)?
    public var onDidSeek: ((Double) -> Void)?
    public var onHeadphoneResume: (() -> Void)?

    private let surfaceView: MPVSurfaceView
    private var mpv: OpaquePointer?
    private var wakeupBox: Unmanaged<MPVWakeupBox>?

    private var loadStartedAt: CFTimeInterval?
    private var loadfileStartedAt: CFTimeInterval = 0
    private(set) var startupTiming = DiagnosticsTrace.MPVTiming()

    private func loadfileElapsedMs(at now: CFTimeInterval = CACurrentMediaTime()) -> Int {
        max(0, Int((now - loadfileStartedAt) * 1000))
    }

    private let firstFrameDisplay = FirstFrameDisplay()
    private(set) var hasDecodedFrame = false
    private let headphones = HeadphonePlayback()
    private var isPreparing = false
    private var waitingForPreparedAudio = false
    private var isActivePlayback = false
    private var fileLoaded = false
    private var isPaused = false
    private var seekPending = false
    private var lastEmitAt = Date.distantPast
    private var desiredRate: Float = 1
    private var loadedEntryID: Int64 = 0
    private var startedEntryID: Int64?
    private var openDeadline: Task<Void, Never>?
    #if os(macOS)
    private var clockWatch = StoppedClockWatch()
    private var clockWatchTask: Task<Void, Never>?
    var voices: VoiceLeveler? {
        didSet { if !isPreparing { MPVSound.voices = voices } }
    }
    private var toldPlaceAt: Double = 0
    #endif
    private let pieceLoader = MPVPieceLoader()
    private var isInPieces = false
    /// The network brings pieces, but more slowly than they play.
    var onSlowNetwork: (() -> Void)?
    private var startedPlayingAt: Double = 0
    private var isStalled = false
    private var nextPrimedFiles: ResolvedStream.PrimedFiles?
    private var limitInitialReadAhead = false
    private var loadedURL: URL?
    private var loadedStartPosition: Double = 0
    private var loadedQualityLabel = "Auto"
    private var currentTitle = ""
    private var currentChannel = ""

    private var sidecarTracks: [CaptionTrack] = []
    private var embeddedCaptionTracks: [PlaybackCaptionTrack] = []
    private var embeddedCaptionIDs: [String: String] = [:]
    private var loudness = AudioLoudness()
    #if os(macOS)
    private lazy var gain = PlaybackGain { [weak self] in
        // Another player may be the one heard.
        if self?.isPreparing == false { MPVSound.level.set(decibels: $0) }
    }
    #else
    /// mpv keeps it when it opens another file or sound output.
    private lazy var gain = PlaybackGain { [weak self] in
        guard let mpv = self?.mpv else { return }
        var gain = $0
        mpv_set_property(mpv, "volume-gain", MPV_FORMAT_DOUBLE, &gain)
    }
    #endif
    private var separateAudioOptions: [MPVSeparateAudio] = []
    /// The separate audio file load() opens: the one last heard, so a quality reload keeps it.
    private var separateAudioChoiceID: String?
    /// Keep a pending choice across quality reloads, without checking it until mpv selects it.
    private var audioAddRequest: UInt64 = 0
    private var pendingSeparateAudio: (request: UInt64, option: MPVSeparateAudio)?
    private var preferredCaptionID: String?
    private var activeSidecarID: String?
    private var sidecarCues: [CaptionCue] = []
    private var captionLoadGeneration = 0

    /// The HLS variants mpv exposed as video tracks, used to turn the Quality menu into a `vid`.
    private struct QualityTrack {
        let id: String
        let width: Int
        let height: Int
        let bitrate: Double
        let label: String
    }
    private var qualityTracks: [QualityTrack] = []

    private enum PropTag: UInt64 {
        case timePos = 1
        case duration = 2
        case pause = 3
        case pausedForCache = 4
        case eofReached = 5
        case speed = 6
        case trackCount = 7
        case audioID = 8
        case videoID = 9
        case subtitleID = 10
        case cacheBuffering = 11
        case seeking = 12
        case demuxerCacheTime = 13
        case videoPrimaries = 14
        case videoGamma = 15
        case videoWidth = 16
        case videoHeight = 17
        case containerFPS = 18
    }

    public init() {
        // The host lays the surface out full-screen before the first frame; this is only a
        // non-zero initial drawable.
        self.surfaceView = MPVSurfaceView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))

        // Apple TV 4K (AppleTV14,1) can decode VP9 in hardware on tvOS 26.2+, but the decoder
        // must be registered before libmpv/ffmpeg queries VideoToolbox.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        surfaceView.onAttach = { [weak self] in
            self?.updateDisplayCriteria()
            self?.scheduleFirstFrame()
        }
        initializeMPV()
        #if os(macOS)
        clockWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: StoppedClockWatch.interval)
                self?.restartStoppedClock()
            }
        }
        #endif
    }

    #if os(macOS)
    /// The kit has to know which sound its gain is for.
    private func tellPlace() {
        guard voices != nil, !isPreparing else { return }
        let place = getDouble("audio-pts")
        guard place.isFinite else { return }
        MPVSound.playing(at: place, rate: Double(snapshot.rate))
        toldPlaceAt = CACurrentMediaTime()
    }

    private func restartStoppedClock() {
        let saysPlaying = snapshot.phase == .playing && !seekPending && !getFlag("core-idle")
        guard clockWatch.needsRestart(position: getDouble("time-pos"), saysPlaying: saysPlaying) else { return }
        Task { await DiagnosticsTrace.shared.addNote("mpv audio restarted") }
        runCommand(["ao-reload"])
    }
    #endif

    isolated deinit {
        openDeadline?.cancel()
        #if os(macOS)
        clockWatchTask?.cancel()
        #endif
        firstFrameDisplay.cancel()
        headphones.stop()
        if let mpv {
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
        }
        wakeupBox?.release()
    }

    /// Destroys the mpv instance early when a diagnostic or host wants it gone before deinit.
    public func shutdown() {
        openDeadline?.cancel()
        firstFrameDisplay.cancel()
        headphones.stop()
        guard let mpv else { return }
        self.mpv = nil
        isActivePlayback = false
        mpv_set_wakeup_callback(mpv, nil, nil)
        mpv_terminate_destroy(mpv)
        wakeupBox?.release()
        wakeupBox = nil
    }

    /// The resolver puts the preferred track first. Quality reloads keep the last one heard.
    func setSeparateAudio(_ options: [MPVSeparateAudio], preferredLanguage: String? = nil,
                          primedFiles: ResolvedStream.PrimedFiles? = nil) {
        nextPrimedFiles = primedFiles
        separateAudioOptions = options
        let matching = preferredLanguage.flatMap { language in
            options.first { $0.languageCode == language } ?? options.first { PlaybackAudioTrack.matches($0.languageCode, language) }
        }
        separateAudioChoiceID = (matching ?? options.first)?.id
        pendingSeparateAudio = nil
    }

    public var playingLoudness: AudioLoudness.Track? {
        let playing = snapshot.audioTracks.first { $0.id == snapshot.selectedAudioTrackID }
        let languages = [playing?.languageCode ?? separateAudioChoice?.languageCode, PlaybackAudioTrack.appLanguage].compactMap { $0 }
        return loudness.track(playing?.label ?? separateAudioChoice?.label, languages: languages)
    }

    private func applyLoudness(gliding: Bool = false) {
        gain.set(loudness.gain(for: playingLoudness, limited: limitsPeaks), gliding: gliding, limited: limitsPeaks)
    }

    public func setLoudness(_ loudness: AudioLoudness, gliding: Bool) {
        self.loudness = loudness
        applyLoudness(gliding: gliding)
    }

    #if os(macOS)
    /// It limits before the sound reaches the system, whatever the output.
    public let limitsPeaks = true
    #else
    public let limitsPeaks = false
    #endif

    /// Of the three seconds `cache-secs` allows.
    public var hasSpareBuffer: Bool {
        snapshot.bufferedSeconds >= min(snapshot.positionSeconds + 2, snapshot.durationSeconds - 1)
    }

    var separateAudioChoice: MPVSeparateAudio? {
        separateAudioOptions.first { $0.id == separateAudioChoiceID }
    }

    public func makePlayerView() -> PlatformView {
        // Keep the exact surface whose layer was passed to mpv as `wid`. Removing it here would
        // detach the renderer on the next SwiftUI update and leave a black screen.
        surfaceView
    }

    // MARK: - Loading and transport

    private var playingIntent: Bool? {
        guard isActivePlayback else { return nil }
        switch snapshot.phase {
        case .idle, .failed, .ended: return nil
        case .loading, .playing, .buffering, .paused: return !isPaused
        }
    }

    /// Only a fresh instance may speculate. Keep its decoder, layer and file together on claim.
    func prepare(stream: ResolvedStream, startPosition: Double) {
        guard loadStartedAt == nil, let mpv else { return }
        isPreparing = true
        // Pause alone would still open the system audio device. Open the external file
        // with the picture, but leave its track unselected until we own the audio route.
        guard mpv_set_property_string(mpv, "options/aid", "no") >= 0,
              mpv_set_property_string(mpv, "pause", "yes") >= 0 else { return }
        setSeparateAudio(stream.separateAudio, primedFiles: stream.selectedPrimedFiles)
        let format = stream.primaryFormat
        load(url: format.url, headers: format.headers, startPosition: startPosition, title: "", channel: "",
             qualityLabel: format.isHLS ? "Auto" : (format.menuLabel ?? format.qualityLabel),
             shouldStartPaused: { true })
    }

    var canPromote: Bool {
        isPreparing && isActivePlayback && playingIntent == false
    }

    func promote(title: String, channel: String, rate: Float, shouldStartPaused: () -> Bool) {
        guard canPromote, let mpv else { return }
        let claimedAt = CACurrentMediaTime()
        loadStartedAt = claimedAt
        startupTiming.claimMs = loadfileElapsedMs(at: claimedAt)
        isPreparing = false
        currentTitle = title
        currentChannel = channel
        applyLoudness()
        #if os(macOS)
        MPVSound.voices = voices
        MPVSound.seeking(to: loadedStartPosition, rate: Double(rate))
        #endif
        startAudio()
        // Hold the video clock until FILE_LOADED can select the prepared audio.
        waitingForPreparedAudio = !fileLoaded
        if fileLoaded {
            guard selectLoadedAudio() else { return }
            refreshTracks()
            updateDisplayCriteria()
        }
        applyRate(rate)
        isPaused = shouldStartPaused()
        snapshot.phase = isPaused ? .paused : .loading
        if !waitingForPreparedAudio && !isPaused { mpv_set_property_string(mpv, "pause", "no") }
        updatePhaseFromPlayer()
        emitSnapshot(force: true)
        updateNowPlaying()
        // A paused file may have already sent its only PLAYBACK_RESTART offscreen.
        scheduleFirstFrame()
    }

    var readAheadSeconds: Double { getDouble("demuxer-readahead-secs") }

    private func configureCache(starting: Bool) -> Bool {
        guard let mpv else { return false }
        // A full 30 seconds of high-bitrate video can evict both the opening
        // and resume fragments from Core's 64 MiB cache before a quick reopen.
        let (bytes, seconds) = if starting {
            ("12MiB", "3")
        } else if limitInitialReadAhead {
            ("24MiB", "12")
        } else {
            ("192MiB", "30")
        }
        return mpv_set_property_string(mpv, "demuxer-max-bytes", bytes) >= 0
            && mpv_set_property_string(mpv, "demuxer-max-back-bytes", starting ? "1MiB" : "64MiB") >= 0
            && mpv_set_property_string(mpv, "demuxer-readahead-secs", seconds) >= 0
    }

    private static let reconnect = "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,reconnect_delay_max=10"

    private func startAudio() {
        activateAudioSession()
        headphones.start(
            isPlaying: { [weak self] in self?.playingIntent },
            setPlaying: { [weak self] playing in
                if playing {
                    self?.onHeadphoneResume?()
                    self?.resume()
                } else {
                    self?.pause()
                }
            }
        )
    }

    public func load(
        url: URL,
        headers: [String: String] = [:],
        startPosition: Double = 0,
        title: String,
        channel: String,
        qualityLabel: String,
        asset: AVURLAsset? = nil,
        shouldStartPaused: () -> Bool = { false }
    ) {
        guard ensureInitialized(), let mpv else {
            fail("Failed to initialize libmpv.")
            return
        }
        #if os(macOS)
        clockWatch = StoppedClockWatch()
        #endif

        // FFmpeg opens both files at zero to read their headers, even on a
        // resume. Limit those local ranges so the server doesn't fetch minutes
        // of audio while the requested video fragment waits for the same session.
        let localPair = nextPrimedFiles.map { pair in
            pair.video == url && pair.audio == separateAudioChoice?.url &&
                pair.video.host == "127.0.0.1" && pair.audio.host == "127.0.0.1"
        } ?? false
        nextPrimedFiles = nil
        limitInitialReadAhead = localPair
        let ranges = localPair ? ",initial_request_size=65536,request_size=524288" : ""
        mpv_set_property_string(mpv, "stream-lavf-o", Self.reconnect + ranges)
        isInPieces = url.scheme == MPVPlaylist.scheme
        if !configureCache(starting: isPreparing || localPair || isInPieces), isPreparing { return }

        captionLoadGeneration += 1
        activeSidecarID = nil
        sidecarCues = []
        qualityTracks = []
        audioAddRequest &+= 1
        preferredCaptionID = nil
        startedEntryID = nil
        // mpv reads a selected sound from its beginning before it seeks to a resume.
        waitingForPreparedAudio = isInPieces && !isPreparing
        loadedURL = url
        loadedStartPosition = max(0, startPosition)
        #if os(macOS)
        if !isPreparing { MPVSound.seeking(to: loadedStartPosition, rate: Double(desiredRate)) }
        #endif
        loadedQualityLabel = qualityLabel
        currentTitle = title
        currentChannel = channel
        firstFrameDisplay.cancel()
        loadStartedAt = CACurrentMediaTime()
        hasDecodedFrame = false
        isStalled = false
        isActivePlayback = true
        fileLoaded = false
        isPaused = false
        seekPending = false
        lastEmitAt = .distantPast

        snapshot = PlaybackSnapshot()
        snapshot.phase = .loading
        snapshot.positionSeconds = loadedStartPosition
        snapshot.rate = desiredRate
        snapshot.activeQualityLabel = qualityLabel
        snapshot.captionTracks = PlaybackCaptionTrack.merged(embedded: [], sidecars: sidecarTracks)

        if !isPreparing { startAudio() }

        if headers.isEmpty {
            mpv_set_property_string(mpv, "http-header-fields", "")
        } else {
            let fields = headers.map { "\($0.key): \($0.value)" }.joined(separator: ",")
            mpv_set_property_string(mpv, "http-header-fields", fields)
        }
        mpv_set_property_string(mpv, "sid", "no")
        mpv_set_property_string(mpv, "vid", "auto")
        var speed = Double(desiredRate)
        mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speed)
        isPaused = shouldStartPaused() || isPaused
        if isPaused { snapshot.phase = .paused }

        applyLoudness()

        openDeadline?.cancel()
        openDeadline = nil
        startupTiming = DiagnosticsTrace.MPVTiming(resuming: loadedStartPosition > 0.5)
        loadfileStartedAt = CACurrentMediaTime()
        guard openFile() else { return }
        if localPair {
            // A silent socket never triggers FFmpeg's reconnect policy. Only time the
            // open, not decoding, seeking, or subsequent range reads.
            openDeadline = Task { [weak self, loadedEntryID] in
                do { try await Task.sleep(for: .milliseconds(1_200)) } catch { return }
                guard let self, !Task.isCancelled, self.loadedEntryID == loadedEntryID,
                      isActivePlayback, !fileLoaded else { return }
                stopPrimedOpen(.deadline)
            }
        }
        emitSnapshot(force: true)
        updateNowPlaying()
    }

    @discardableResult
    private func openFile() -> Bool {
        guard let mpv, let loadedURL else { return false }
        mpv_set_property_string(mpv, "start", loadedStartPosition > 0.5 ? String(format: "+%.3f", loadedStartPosition) : "none")
        if !isPreparing { mpv_set_property_string(mpv, "aid", waitingForPreparedAudio ? "no" : "auto") }
        mpv_set_property_string(mpv, "pause", isPaused || waitingForPreparedAudio ? "yes" : "no")
        // Open both tracks as one file. A synchronous audio-add after FILE_LOADED
        // blocks the UI while the video-only clock runs ahead. Length-quote signed URLs.
        var command = ["loadfile", loadedURL.absoluteString, "replace"]
        if let audio = separateAudioChoice?.url.absoluteString {
            command += ["-1", "audio-files-append=%\(audio.utf8.count)%\(audio)"]
        }
        guard runCommand(command) else {
            fail("The stream failed to open.")
            return false
        }
        // loadfile replaces the playlist. A queued FILE_LOADED can still belong to the old entry.
        loadedEntryID = getInt64("playlist/0/id")
        return true
    }

    public func play() {
        headphones.cancelResume()
        guard ensureInitialized() else { return }
        activateAudioSession()
        resume()
    }

    private func resume() {
        guard let mpv else { return }
        if case .ended(let reason) = snapshot.phase {
            go(to: reason == .networkInterruption ? snapshot.positionSeconds : 0)
        }
        if !waitingForPreparedAudio { mpv_set_property_string(mpv, "pause", "no") }
        isPaused = false
        snapshot.phase = !hasDecodedFrame ? .loading : (snapshot.isSeeking ? .buffering : .playing)
        emitSnapshot(force: true)
        updateNowPlaying()
    }

    public func pause() {
        headphones.cancelResume()
        guard let mpv, playingIntent != nil else { return }
        mpv_set_property_string(mpv, "pause", "yes")
        isPaused = true
        snapshot.phase = .paused
        emitSnapshot(force: true)
        updateNowPlaying()
    }

    public func togglePlayPause() {
        if playingIntent == true {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) {
        guard mpv != nil else { return }
        let upper = snapshot.durationSeconds > 0 ? snapshot.durationSeconds : .greatestFiniteMagnitude
        let target = max(0, min(upper, seconds))
        snapshot.positionSeconds = target
        snapshot.isSeeking = true
        seekPending = true
        isStalled = false
        emitSnapshot(force: true)
        go(to: target)
    }

    private func go(to target: Double) {
        #if os(macOS)
        MPVSound.seeking(to: target)
        #endif
        // mpv can't go back in a piece it has begun to read, and goes on in the next one.
        if isInPieces, !fileLoaded || !isBuffered(target) {
            loadedStartPosition = target
            fileLoaded = false
            startedEntryID = nil
            audioAddRequest &+= 1
            waitingForPreparedAudio = true
            if !isPaused { snapshot.phase = .buffering }
            emitSnapshot(force: true)
            openFile()
        } else {
            runCommand(["seek", String(format: "%.3f", target), "absolute+exact"])
        }
    }

    private func isBuffered(_ target: Double) -> Bool {
        let here = getDouble("time-pos")
        guard let range = bufferedRanges().first(where: { $0.contains(here) }) else { return false }
        // The sound's first piece can begin up to its length after the picture's.
        return range.contains(target) && (range.lowerBound < 1 || target > range.lowerBound + 10)
    }

    public func setRate(_ rate: Float) {
        applyRate(rate)
        emitSnapshot(force: true)
        updateNowPlaying()
    }

    private func applyRate(_ rate: Float) {
        desiredRate = max(0.25, min(4, rate))
        snapshot.rate = desiredRate
        if let mpv {
            var speed = Double(desiredRate)
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speed)
        }
    }

    public func stop() {
        openDeadline?.cancel()
        firstFrameDisplay.cancel()
        if isPreparing {
            shutdown()
            return
        }
        gain.endGlide()
        #if os(macOS)
        voices = nil
        #endif
        headphones.stop()
        isActivePlayback = false
        PlaybackPlatform.clearDisplayMatch(in: surfaceView)
        fileLoaded = false
        pieceLoader.setPatient(false)
        seekPending = false
        captionLoadGeneration += 1
        activeSidecarID = nil
        sidecarCues = []
        qualityTracks = []
        audioAddRequest &+= 1
        preferredCaptionID = nil
        if let mpv {
            mpv_set_property_string(mpv, "start", "none")
            runCommand(["stop"])
        }
        snapshot = PlaybackSnapshot()
        snapshot.phase = .ended(.userStopped)
        emitSnapshot(force: true)
        PlaybackPlatform.releaseAudio()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Audio, captions and quality

    public func selectAudioTrack(id: String?) {
        guard let mpv else { return }
        if let id, !snapshot.audioTracks.contains(where: { $0.id == id }) { return }
        let option = separateAudioOptions.first { Self.separateTrackID($0) == id }
        if let pending = pendingSeparateAudio, pending.request == audioAddRequest, pending.option == option { return }
        pendingSeparateAudio = nil
        audioAddRequest &+= 1
        if let option {
            let loaded = mpvAudioTracks().first { $0.externalURL == option.url.absoluteString }
            if let loaded, loaded.selected || !isInPieces {
                changeAudio(to: loaded.id)
            } else {
                if let loaded { runCommand(["audio-remove", loaded.id]) }
                // Opens the language's file off the main thread; the checkmark moves once mpv
                // reports the new track playing, and a failed open leaves the old one.
                let arguments = ["audio-add", option.url.absoluteString, "auto", option.label, option.languageCode ?? ""]
                if runCommandAsync(arguments, reply: audioAddRequest) {
                    pendingSeparateAudio = (audioAddRequest, option)
                }
                Task { await DiagnosticsTrace.shared.addNote("mpv audio-add") }
            }
        } else {
            changeAudio(to: id ?? "auto")
        }
        // Settings shows what mpv selected, never the request.
        refreshTracks()
        emitSnapshot(force: true)
    }

    private func changeAudio(to id: String) {
        #if os(macOS)
        MPVSound.seeking(to: getDouble("time-pos"))
        #endif
        mpv_set_property_string(mpv, "aid", id)
    }

    public func setSidecarCaptionTracks(_ tracks: [CaptionTrack]) {
        sidecarTracks = tracks
        if activeSidecarID != nil, !tracks.contains(where: { "sidecar:\($0.id)" == activeSidecarID }) {
            selectCaptionTrack(id: nil)
            return
        }
        snapshot.captionTracks = PlaybackCaptionTrack.merged(embedded: embeddedCaptionTracks, sidecars: tracks)
        if let selected = snapshot.selectedCaptionTrackID,
           !snapshot.captionTracks.contains(where: { $0.id == selected }) {
            selectCaptionTrack(id: nil)
        } else {
            emitSnapshot(force: true)
        }
    }

    public func selectCaptionTrack(id: String?) {
        guard let mpv else { return }
        if let id, !snapshot.captionTracks.contains(where: { $0.id == id }) { return }

        captionLoadGeneration += 1
        let generation = captionLoadGeneration
        activeSidecarID = nil
        sidecarCues = []
        snapshot.captionText = nil
        snapshot.captionRuns = []
        preferredCaptionID = id
        snapshot.selectedCaptionTrackID = id

        if let id, let sidecar = sidecarTracks.first(where: { "sidecar:\($0.id)" == id }) {
            mpv_set_property_string(mpv, "sid", "no")
            activeSidecarID = id
            loadSidecarCues(sidecar, generation: generation)
        } else if let id, let sid = embeddedCaptionIDs[id] {
            mpv_set_property_string(mpv, "sid", sid)
        } else {
            mpv_set_property_string(mpv, "sid", "no")
        }
        emitSnapshot(force: true)
    }

    public func selectQuality(label: String?, shouldStartPaused: () -> Bool) {
        guard let mpv else { return }
        if let label,
           !snapshot.qualityOptions.contains(where: { $0.label == label }) {
            return
        }
        if playingIntent == true, shouldStartPaused() { pause() }
        if let label {
            let matches = qualityTracks.filter { $0.label == label }
            guard let track = matches.max(by: { $0.bitrate < $1.bitrate }) else { return }
            guard mpv_set_property_string(mpv, "vid", track.id) >= 0 else { return }
        } else {
            guard mpv_set_property_string(mpv, "vid", "auto") >= 0 else { return }
        }
        snapshot.selectedQualityLabel = label
        // A successful vid change precedes the decoder's first picture on that track.
        // Keep reporting the last picture until video-params changes.
        emitSnapshot(force: true)
    }

    // MARK: - mpv setup and events

    @discardableResult
    private func ensureInitialized() -> Bool {
        if mpv != nil { return true }
        initializeMPV()
        return mpv != nil
    }

    private func initializeMPV() {
        guard mpv == nil else { return }
        guard let handle = mpv_create() else {
            fail("Failed to initialize libmpv.")
            return
        }

        mpv_request_log_messages(handle, "warn")

        let wid = Int64(Int(bitPattern: Unmanaged.passUnretained(surfaceView.metalLayer).toOpaque()))
        var widValue = wid
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &widValue)

        setOption(handle, "vo", "gpu-next")
        setOption(handle, "gpu-api", "vulkan")
        setOption(handle, "gpu-context", "moltenvk")
        setOption(handle, "hwdec", "videotoolbox")
        setOption(handle, "hwdec-software-fallback", "yes")
        setOption(handle, "target-colorspace-hint", "yes")
        setOption(handle, "video-rotate", "no")
        setOption(handle, "keep-open", "yes")
        setOption(handle, "osc", "no")
        setOption(handle, "osd-level", "0")
        setOption(handle, "input-default-bindings", "no")
        setOption(handle, "input-vo-keyboard", "no")
        setOption(handle, "subs-match-os-language", "no")
        setOption(handle, "subs-fallback", "yes")
        setOption(handle, "hls-bitrate", "max")
        setOption(handle, "audio-exclusive", "no")
        setOption(handle, "cache", "yes")
        // mpv uses the larger of cache-secs and demuxer-readahead-secs.
        // The default cache-secs otherwise defeats both of our time limits.
        setOption(handle, "cache-secs", "3")
        // The default stops at 12 dB. The track's peak is what limits a raise.
        setOption(handle, "volume-gain-max", "60")
        setOption(handle, "network-timeout", "60")
        setOption(handle, "user-agent", "YouTubeTV/0.1 (Apple TV; tvOS)")

        #if os(macOS)
        // mpv's own scripts run on LuaJIT, whose generated code the hardened runtime kills the app for.
        for script in ["ytdl", "load-stats-overlay", "load-console", "load-auto-profiles", "load-select",
                       "load-positioning", "load-commands", "load-context-menu"] {
            setOption(handle, script, "no")
        }
        // mpv's Core Audio output can't open on current macOS, and leaves a listener on freed memory that
        // crashes the app at the next change of output.
        setOption(handle, "ao", "avfoundation")
        // The limiter only takes floating point.
        setOption(handle, "audio-format", "float")
        MPVSound.start()
        #endif

        let status = mpv_initialize(handle)
        guard status >= 0 else {
            let message = "mpv_initialize failed: \(String(cString: mpv_error_string(status)))"
            mpv_terminate_destroy(handle)
            fail(message)
            return
        }
        mpv = handle
        pieceLoader.register(with: handle)

        mpv_observe_property(handle, PropTag.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.pausedForCache.rawValue, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.eofReached.rawValue, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.speed.rawValue, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.trackCount.rawValue, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.audioID.rawValue, "aid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.videoID.rawValue, "vid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.subtitleID.rawValue, "sid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.cacheBuffering.rawValue, "cache-buffering-state", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.seeking.rawValue, "seeking", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.demuxerCacheTime.rawValue, "demuxer-cache-time", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.videoPrimaries.rawValue, "video-params/primaries", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.videoGamma.rawValue, "video-params/gamma", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.videoWidth.rawValue, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.videoHeight.rawValue, "video-params/h", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.containerFPS.rawValue, "container-fps", MPV_FORMAT_DOUBLE)

        let box = Unmanaged.passRetained(MPVWakeupBox(self))
        wakeupBox = box
        mpv_set_wakeup_callback(handle, mpvWakeupCallback, box.toOpaque())
    }

    private func selectLoadedAudio() -> Bool {
        guard let mpv else { return false }
        let tracks = mpvAudioTracks()
        let choice: MPVAudioTrack?
        if let external = separateAudioChoice {
            choice = tracks.first { $0.externalURL == external.url.absoluteString }
        } else {
            choice = preferredEmbeddedAudio(tracks)
            if choice == nil { return true }
        }
        guard let choice, isPreparing || choice.selected || mpv_set_property_string(mpv, "aid", choice.id) >= 0 else {
            logOpenFailure(.audio)
            runCommand(["stop"])
            fail("The audio stream couldn’t load. Try again.")
            return false
        }
        return true
    }

    fileprivate func drainEvents() {
        guard let mpv else { return }
        while self.mpv == mpv, let eventPointer = mpv_wait_event(mpv, 0) {
            let event = eventPointer.pointee
            switch event.event_id {
            case MPV_EVENT_NONE:
                return

            case MPV_EVENT_START_FILE:
                startedEntryID = event.data?.assumingMemoryBound(to: mpv_event_start_file.self).pointee.playlist_entry_id

            case MPV_EVENT_LOG_MESSAGE:
                // FFmpeg retries immediately, then sleeps 1 + 3 + 7 seconds. Only
                // interrupt the first sleep at byte zero on a primed local open.
                // The deadline also covers silent sockets and other FFmpeg versions.
                guard isActivePlayback, !fileLoaded, startedEntryID == loadedEntryID,
                      openDeadline?.isCancelled == false,
                      let message = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee,
                      message.log_level == MPV_LOG_LEVEL_WARN, strcmp(message.prefix, "ffmpeg") == 0 else { break }
                let prefix = "http: Will reconnect at 0 in 1 second(s)"
                if strncmp(message.text, prefix, prefix.utf8.count) == 0 {
                    stopPrimedOpen(.reconnect)
                }

            case MPV_EVENT_FILE_LOADED:
                guard isActivePlayback, startedEntryID == loadedEntryID else { break }
                openDeadline?.cancel()
                if startupTiming.fileLoadedMs == nil { startupTiming.fileLoadedMs = loadfileElapsedMs() }
                if !isPreparing { Task { await DiagnosticsTrace.shared.addNote("mpv file loaded") } }
                fileLoaded = true
                if isPaused { mpv_set_property_string(mpv, "pause", "yes") }
                updateDisplayCriteria()
                mpv_set_property_string(mpv, "start", "none")
                let duration = getDouble("duration")
                if duration.isFinite, duration > 0 { snapshot.durationSeconds = duration }
                guard selectLoadedAudio() else { break }
                if waitingForPreparedAudio {
                    waitingForPreparedAudio = false
                    if !isPaused { mpv_set_property_string(mpv, "pause", "no") }
                }
                refreshTracks()
                if let pending = pendingSeparateAudio {
                    pendingSeparateAudio = nil
                    selectAudioTrack(id: Self.separateTrackID(pending.option))
                }
                updatePhaseFromPlayer()
                emitSnapshot(force: true)

            case MPV_EVENT_PLAYBACK_RESTART:
                guard isActivePlayback, fileLoaded else { break }
                startedPlayingAt = CACurrentMediaTime()
                #if os(macOS)
                tellPlace()
                #endif
                if seekPending { finishSeek() }
                if !hasDecodedFrame {
                    startupTiming.firstRestartMs = loadfileElapsedMs()
                    hasDecodedFrame = true
                    pieceLoader.setPatient(true)
                    let position = getDouble("time-pos")
                    if position.isFinite, position >= 0 { snapshot.positionSeconds = position }
                }
                scheduleFirstFrame()
                updatePhaseFromPlayer()
                emitSnapshot(force: true)

            case MPV_EVENT_END_FILE:
                guard isActivePlayback,
                      let data = event.data?.assumingMemoryBound(to: mpv_event_end_file.self) else { break }
                let end = data.pointee
                guard end.playlist_entry_id == loadedEntryID else { break }
                if end.reason == MPV_END_FILE_REASON_ERROR {
                    let code = end.error
                    logOpenFailure(.player, code: code)
                    let message = code < 0
                        ? String(cString: mpv_error_string(code))
                        : "The stream failed to open."
                    if !isPreparing { Task { await DiagnosticsTrace.shared.addNote("mpv error") } }
                    fail(message)
                } else if end.reason == MPV_END_FILE_REASON_EOF {
                    handleEndOfFile()
                }

            case MPV_EVENT_COMMAND_REPLY:
                guard let pending = pendingSeparateAudio, pending.request == event.reply_userdata else { break }
                guard isActivePlayback, fileLoaded, pending.request == audioAddRequest else { break }
                pendingSeparateAudio = nil
                if event.error >= 0,
                   let track = mpvAudioTracks().first(where: { $0.externalURL == pending.option.url.absoluteString }) {
                    changeAudio(to: track.id)
                } else {
                    Task { await DiagnosticsTrace.shared.addNote("mpv audio-add failed") }
                }
                refreshTracks()
                emitSnapshot(force: true)

            case MPV_EVENT_PROPERTY_CHANGE:
                guard let property = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                      let tag = PropTag(rawValue: event.reply_userdata) else { break }
                handlePropertyChange(tag: tag, property: property)

            default:
                break
            }
        }
    }

    private func handlePropertyChange(tag: PropTag, property: mpv_event_property) {
        switch tag {
        case .timePos:
            guard property.format == MPV_FORMAT_DOUBLE,
                  let data = property.data?.assumingMemoryBound(to: Double.self) else { return }
            let value = data.pointee
            guard value.isFinite, value >= 0 else { return }
            guard fileLoaded else { return }
            snapshot.positionSeconds = value
            // Grow the buffer on playback progress, never while sitting on a
            // focused card or paused at the opening frame.
            if limitInitialReadAhead, snapshot.firstFrameMs != nil, abs(value - loadedStartPosition) >= 8 {
                limitInitialReadAhead = false
                _ = configureCache(starting: false)
            }
            #if os(macOS)
            if CACurrentMediaTime() - toldPlaceAt >= 0.25 { tellPlace() }
            #endif
            refreshSidecarCaption()
            let now = Date()
            if now.timeIntervalSince(lastEmitAt) >= 0.1 {
                emitSnapshot()
            }

        case .duration:
            guard property.format == MPV_FORMAT_DOUBLE,
                  let data = property.data?.assumingMemoryBound(to: Double.self) else { return }
            let value = data.pointee
            if value.isFinite, value > 0 { snapshot.durationSeconds = value }
            emitSnapshot()

        case .pause:
            // A queued property change can predate the current file or the latest Pause.
            guard fileLoaded, property.format == MPV_FORMAT_FLAG else { return }
            isPaused = getFlag("pause")
            updatePhaseFromPlayer()
            emitSnapshot()

        case .pausedForCache:
            guard property.format == MPV_FORMAT_FLAG,
                  let data = property.data?.assumingMemoryBound(to: Int32.self) else { return }
            if data.pointee != 0, fileLoaded, !isPaused, snapshot.phase != .loading {
                snapshot.phase = .buffering
                // A start and a seek have little ahead of them.
                isStalled = isInPieces && CACurrentMediaTime() - startedPlayingAt > 4
            } else {
                updatePhaseFromPlayer()
                if data.pointee == 0, isStalled {
                    isStalled = false
                    if !isPaused, !pieceLoader.failedJustNow { onSlowNetwork?() }
                }
            }
            emitSnapshot()

        case .eofReached:
            guard property.format == MPV_FORMAT_FLAG,
                  let data = property.data?.assumingMemoryBound(to: Int32.self) else { return }
            if data.pointee != 0 { handleEndOfFile() }

        case .speed:
            guard property.format == MPV_FORMAT_DOUBLE,
                  let data = property.data?.assumingMemoryBound(to: Double.self) else { return }
            let value = data.pointee
            if value.isFinite, value > 0 { snapshot.rate = Float(value) }
            emitSnapshot()

        case .trackCount, .audioID, .videoID, .subtitleID:
            guard fileLoaded else { return }
            refreshTracks()
            emitSnapshot(force: true)

        case .cacheBuffering:
            guard property.format == MPV_FORMAT_INT64,
                  let data = property.data?.assumingMemoryBound(to: Int64.self) else { return }
            if snapshot.phase == .buffering, (0...100).contains(data.pointee) {
                snapshot.bufferedSeconds = snapshot.positionSeconds
            }

        case .seeking:
            guard property.format == MPV_FORMAT_FLAG,
                  let data = property.data?.assumingMemoryBound(to: Int32.self) else { return }
            let seeking = data.pointee != 0
            snapshot.isSeeking = seeking
            if !seeking, seekPending { finishSeek() }
            if seeking, fileLoaded, !isPaused { snapshot.phase = .buffering }
            emitSnapshot(force: true)

        case .videoPrimaries, .videoGamma, .videoWidth, .videoHeight, .containerFPS:
            updateDisplayCriteria()

        case .demuxerCacheTime:
            guard property.format == MPV_FORMAT_DOUBLE,
                  let data = property.data?.assumingMemoryBound(to: Double.self) else { return }
            let end = data.pointee
            guard end.isFinite, end > 0 else { return }
            let capped = snapshot.durationSeconds > 0 ? min(snapshot.durationSeconds, end) : end
            if capped > snapshot.positionSeconds {
                snapshot.bufferedSeconds = capped
            }
        }
    }

    private func updateDisplayCriteria() {
        guard !isPreparing, isActivePlayback, fileLoaded else { return }
        let width = Int(getInt64("video-params/w"))
        let height = Int(getInt64("video-params/h"))
        let fps = getDouble("container-fps")
        let primaries = getString("video-params/primaries").lowercased()
        let gamma = getString("video-params/gamma").lowercased()
        guard width > 0, height > 0, fps > 1 else { return }
        var extensions: [CFString: Any] = [:]
        snapshot.videoWidth = width
        snapshot.videoHeight = height
        snapshot.videoFrameRate = fps
        refreshPlayingQuality()
        snapshot.videoColorPrimaries = primaries.isEmpty ? nil : primaries
        snapshot.videoTransferFunction = gamma.isEmpty ? nil : gamma
        snapshot.videoDynamicRange = switch gamma {
        case "pq", "smpte-st-2084": .hdr10
        case "hlg", "arib-std-b67": .hlg
        default: .sdr
        }
        if primaries.contains("2020") {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        } else {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }
        if gamma == "pq" || gamma == "smpte-st-2084" {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        } else if gamma == "hlg" || gamma == "arib-std-b67" {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        } else {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_VP9, width: Int32(width), height: Int32(height),
                extensions: extensions as CFDictionary, formatDescriptionOut: &description) == noErr,
              let description else { return }
        #if os(tvOS)
        if let window = surfaceView.window, window.responds(to: NSSelectorFromString("avDisplayManager")),
           window.avDisplayManager.isDisplayCriteriaMatchingEnabled {
            window.avDisplayManager.preferredDisplayCriteria = AVDisplayCriteria(
                refreshRate: Float(fps), formatDescription: description
            )
        }
        #endif
        Task { await DiagnosticsTrace.shared.recordDisplay(width: width, height: height, primaries: primaries, transfer: gamma) }
    }

    private func finishSeek() {
        guard seekPending else { return }
        seekPending = false
        snapshot.isSeeking = false
        let position = getDouble("time-pos")
        if position.isFinite, position >= 0 {
            snapshot.positionSeconds = position
        }
        updatePhaseFromPlayer()
        emitSnapshot(force: true)
        updateNowPlaying()
        onDidSeek?(snapshot.positionSeconds)
    }

    private func scheduleFirstFrame() {
        guard !isPreparing, hasDecodedFrame, snapshot.firstFrameMs == nil, playingIntent != nil else { return }
        firstFrameDisplay.schedule(in: surfaceView) { [weak self] in
            guard let self, playingIntent != nil, !seekPending, let started = loadStartedAt else { return }
            let now = CACurrentMediaTime()
            startupTiming.visibleMs = loadfileElapsedMs(at: now)
            let milliseconds = max(1, Int((now - started) * 1000))
            snapshot.firstFrameMs = milliseconds
            // Claiming a prepared player can precede the first decoded picture.
            _ = configureCache(starting: false)
            emitSnapshot(force: true)
            onFirstFrame?(milliseconds)
            Task { await DiagnosticsTrace.shared.addNote("mpv first frame") }
        }
    }

    private func updatePhaseFromPlayer() {
        guard isActivePlayback, fileLoaded, hasDecodedFrame else { return }
        if getFlag("eof-reached") {
            if case .ended = snapshot.phase { return }
            handleEndOfFile()
        } else if isPaused {
            snapshot.phase = .paused
        } else if getFlag("paused-for-cache") {
            snapshot.phase = .buffering
        } else {
            snapshot.phase = .playing
        }
    }

    private func handleEndOfFile() {
        guard isActivePlayback, fileLoaded else { return }
        headphones.cancelResume()
        let position = getDouble("time-pos")
        if position.isFinite, position >= 0 { snapshot.positionSeconds = position }
        // For mpv, a piece that couldn't be loaded ends the video.
        let isCut = isInPieces && snapshot.durationSeconds - snapshot.positionSeconds > 5
        if !hasDecodedFrame, snapshot.durationSeconds <= 0 || isCut {
            fail("The stream ended before playback started.")
            return
        }
        snapshot.isSeeking = false
        seekPending = false
        isPaused = true
        snapshot.phase = .ended(isCut ? .networkInterruption : .verifiedAudioVideoEnd)
        emitSnapshot(force: true)
    }

    // MARK: - Track list

    private func refreshTracks() {
        guard mpv != nil else { return }
        let count = Int(getInt64("track-list/count"))
        guard count > 0 else { return }

        var embedded: [PlaybackCaptionTrack] = []
        var captionIDs: [String: String] = [:]
        var variants: [PlaybackVariant] = []
        var tracks: [QualityTrack] = []
        var selectedSubtitleID: String?

        for index in 0..<count {
            let prefix = "track-list/\(index)"
            let type = getString("\(prefix)/type")
            let id = getString("\(prefix)/id")
            guard !id.isEmpty else { continue }
            let title = getString("\(prefix)/title")
            let language = getString("\(prefix)/lang")
            let codec = getString("\(prefix)/codec").uppercased()
            let selected = getFlag("\(prefix)/selected")

            switch type {
            case "video":
                let width = Int(getInt64("\(prefix)/demux-w"))
                let height = Int(getInt64("\(prefix)/demux-h"))
                let bitrate = Double(getInt64("\(prefix)/hls-bitrate"))
                guard width > 0, height > 0 else { continue }
                // Each track's own rate, so a 60 fps track keeps its label whether or not it plays.
                let trackFPS = getDouble("\(prefix)/demux-fps")
                let playingFPS = getDouble("container-fps")
                // The header of a video in pieces names no frame rate.
                let frameRate: Double? = trackFPS > 0 ? trackFPS : (selected && playingFPS > 0 ? playingFPS : nil)
                let label = qualityLabel(width: width, height: height, frameRate: frameRate)
                let track = QualityTrack(id: id, width: width, height: height, bitrate: bitrate, label: label)
                tracks.append(track)
                variants.append(PlaybackVariant(
                    width: width,
                    height: height,
                    frameRate: frameRate,
                    peakBitRate: bitrate,
                    namesCodec: true
                ))

            case "sub":
                let label = trackLabel(title: title, language: language, codec: codec, fallback: "Subtitles \(embedded.count + 1)")
                let captionID = "embedded:\(id)"
                embedded.append(PlaybackCaptionTrack(
                    id: captionID,
                    label: label,
                    languageCode: language.isEmpty ? nil : language,
                    isEmbedded: true
                ))
                captionIDs[captionID] = id
                if selected { selectedSubtitleID = id }

            default:
                continue
            }
        }

        // Settings lists what mpv decodes and checks the track it reports selected, never a
        // request. Separate files show under the resolver's labels whether open yet or not.
        let loaded = mpvAudioTracks()
        let separateURLs = Set(separateAudioOptions.map { $0.url.absoluteString })
        let own = loaded.filter { !separateURLs.contains($0.externalURL ?? "") }
        var audio = own.map { PlaybackAudioTrack(id: $0.id, label: $0.label, languageCode: $0.language) }
        var selectedAudio = own.first(where: \.selected)?.id
        audio += separateAudioOptions.map { option in
            PlaybackAudioTrack(id: Self.separateTrackID(option), label: option.label, languageCode: option.languageCode)
        }
        if let playing = loaded.first(where: \.selected), let url = playing.externalURL,
           let option = separateAudioOptions.first(where: { $0.url.absoluteString == url }) {
            selectedAudio = Self.separateTrackID(option)
            separateAudioChoiceID = option.id
        }
        snapshot.audioTracks = audio
        snapshot.selectedAudioTrackID = selectedAudio
        applyLoudness()

        embeddedCaptionTracks = embedded
        embeddedCaptionIDs = captionIDs
        snapshot.captionTracks = PlaybackCaptionTrack.merged(embedded: embedded, sidecars: sidecarTracks)

        if activeSidecarID == nil {
            if let selectedSubtitleID,
               let caption = embedded.first(where: { captionIDs[$0.id] == selectedSubtitleID }) {
                snapshot.selectedCaptionTrackID = caption.id
                preferredCaptionID = caption.id
            } else if preferredCaptionID == nil {
                snapshot.selectedCaptionTrackID = nil
            }
        }
        if let preferredCaptionID,
           !snapshot.captionTracks.contains(where: { $0.id == preferredCaptionID }) {
            snapshot.selectedCaptionTrackID = nil
            self.preferredCaptionID = nil
        }

        let options = PlaybackQualityOption.options(from: variants, hardwareDecodesVP9: true)
        snapshot.qualityOptions = tracks.count > 1 ? options : []
        qualityTracks = tracks.count > 1 ? tracks : []
        if tracks.count > 1 {
            refreshPlayingQuality()
            if let selected = snapshot.selectedQualityLabel,
               !options.contains(where: { $0.label == selected }) {
                snapshot.selectedQualityLabel = nil
            }
        } else {
            snapshot.playingQualityLabel = nil
            snapshot.activeQualityLabel = loadedQualityLabel
        }
    }

    private func refreshPlayingQuality() {
        guard !qualityTracks.isEmpty, snapshot.videoWidth > 0, snapshot.videoHeight > 0 else { return }
        let playing = qualityLabel(width: snapshot.videoWidth, height: snapshot.videoHeight, frameRate: snapshot.videoFrameRate)
        snapshot.playingQualityLabel = playing
        snapshot.activeQualityLabel = playing
    }

    private struct MPVAudioTrack {
        let id: String
        let label: String
        let language: String?
        let externalURL: String?
        let selected: Bool
        let isOriginal: Bool
        let isDefault: Bool
    }

    /// mpv's audio tracks as it reports them now, `selected` being the one it decodes.
    private func mpvAudioTracks() -> [MPVAudioTrack] {
        var result: [MPVAudioTrack] = []
        for index in 0..<Int(getInt64("track-list/count")) {
            let prefix = "track-list/\(index)"
            guard getString("\(prefix)/type") == "audio" else { continue }
            let id = getString("\(prefix)/id")
            guard !id.isEmpty else { continue }
            let title = getString("\(prefix)/title")
            let language = getString("\(prefix)/lang")
            let external = getFlag("\(prefix)/external") ? getString("\(prefix)/external-filename") : ""
            result.append(MPVAudioTrack(
                id: id,
                label: trackLabel(title: title, language: language, codec: getString("\(prefix)/codec").uppercased(),
                                  fallback: "Audio \(result.count + 1)"),
                language: language.isEmpty ? nil : language,
                externalURL: external.isEmpty ? nil : external,
                selected: getFlag("\(prefix)/selected"),
                isOriginal: title.localizedCaseInsensitiveContains("original"),
                isDefault: getFlag("\(prefix)/default")
            ))
        }
        return result
    }

    /// The track in the app's language, then the original, then the stream's default.
    private func preferredEmbeddedAudio(_ tracks: [MPVAudioTrack]) -> MPVAudioTrack? {
        let base = { (code: String) -> String in
            let language = Locale(identifier: code).language.languageCode
            return (language?.identifier(.alpha2) ?? language?.identifier ?? code).lowercased()
        }
        let appLanguage = Bundle.main.preferredLocalizations.first.map(base)
        return tracks.min { lhs, rhs in
            // On a tie mpv's own pick stays.
            func rank(_ track: MPVAudioTrack) -> (Int, Int, Int, Int) {
                let matches = appLanguage != nil && track.language.map(base) == appLanguage
                return (matches ? 0 : 1, track.isOriginal ? 0 : 1, track.isDefault ? 0 : 1, track.selected ? 0 : 1)
            }
            return rank(lhs) < rank(rhs)
        }
    }

    private static func separateTrackID(_ option: MPVSeparateAudio) -> String { "separate:\(option.id)" }

    private func qualityLabel(width: Int, height: Int, frameRate: Double?) -> String {
        let short = Double(min(width, height))
        let long = Double(max(width, height))
        let lines = max(short, long * 9 / 16)
        let steps = [144, 240, 360, 480, 720, 1080, 1440, 2160, 4320]
        let step = steps.min { abs(log(Double($0) / lines)) < abs(log(Double($1) / lines)) } ?? 0
        let fps = Int((frameRate ?? 0).rounded())
        return fps >= 48 ? "\(step)p\(fps)" : "\(step)p"
    }

    private func trackLabel(title: String, language: String, codec: String, fallback: String) -> String {
        let languageName = language.isEmpty
            ? nil
            : Locale.current.localizedString(forLanguageCode: language)?.localizedCapitalized ?? language.uppercased()
        var parts: [String] = []
        if !title.isEmpty {
            parts.append(title)
            if let languageName, !title.localizedCaseInsensitiveContains(languageName) {
                parts.append(languageName)
            }
        } else if let languageName {
            parts.append(languageName)
        } else {
            parts.append(fallback)
        }
        if !codec.isEmpty {
            let pretty = codec
                .replacingOccurrences(of: "EAC3", with: "Dolby Digital+")
                .replacingOccurrences(of: "AC3", with: "Dolby Digital")
                .replacingOccurrences(of: "SUBRIP", with: "SRT")
            parts.append(pretty)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Sidecar captions

    private func loadSidecarCues(_ track: CaptionTrack, generation: Int) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let (data, _) = try await URLSession.shared.data(from: track.url)
                guard !Task.isCancelled,
                      self.captionLoadGeneration == generation,
                      self.activeSidecarID == "sidecar:\(track.id)",
                      let text = String(data: data, encoding: .utf8) else { return }
                self.sidecarCues = WebVTTParser.parse(text)
                self.refreshSidecarCaption()
                self.emitSnapshot(force: true)
            } catch {
                guard self.captionLoadGeneration == generation else { return }
                self.sidecarCues = []
                self.refreshSidecarCaption()
                self.emitSnapshot(force: true)
            }
        }
    }

    private func refreshSidecarCaption() {
        guard activeSidecarID != nil else { return }
        let text = CaptionCue.text(at: snapshot.positionSeconds, in: sidecarCues)
        guard snapshot.captionText != text else { return }
        snapshot.captionText = text
        snapshot.captionRuns = []
    }

    // MARK: - Errors, audio focus and Now Playing

    private func stopPrimedOpen(_ reason: DiagnosticsTrace.OpenFailure.Reason) {
        logOpenFailure(reason)
        runCommand(["stop"])
        fail("The local stream couldn’t open.")
    }

    private func logOpenFailure(_ reason: DiagnosticsTrace.OpenFailure.Reason, code: Int32? = nil) {
        guard !hasDecodedFrame else { return }
        let failure = DiagnosticsTrace.OpenFailure(timestamp: Date(), reason: reason, elapsedMs: loadfileElapsedMs(),
                                                   fileLoaded: fileLoaded, preparing: isPreparing, code: code)
        Task { await DiagnosticsTrace.shared.recordOpenFailure(failure) }
    }

    private func fail(_ message: String) {
        openDeadline?.cancel()
        firstFrameDisplay.cancel()
        if isActivePlayback && !isPreparing { PlaybackPlatform.releaseAudio() }
        headphones.stop()
        isActivePlayback = false
        fileLoaded = false
        seekPending = false
        isPaused = true
        snapshot.isSeeking = false
        snapshot.phase = .failed(message)
        emitSnapshot(force: true)
    }

    private func activateAudioSession() {
        PlaybackPlatform.activateExclusiveAudio()
    }

    private func updateNowPlaying() {
        guard !isPreparing else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPMediaItemPropertyArtist: currentChannel,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.positionSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.phase == .playing ? Double(snapshot.rate) : 0,
        ]
        if snapshot.durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = snapshot.durationSeconds
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func emitSnapshot(force: Bool = false) {
        guard !isPreparing else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastEmitAt) >= 0.05 else { return }
        lastEmitAt = now
        onSnapshotChange?(snapshot)
    }

    // MARK: - libmpv C helpers

    private func setOption(_ handle: OpaquePointer, _ name: String, _ value: String) {
        _ = mpv_set_option_string(handle, name, value)
    }

    @discardableResult
    private func runCommand(_ arguments: [String]) -> Bool {
        guard let mpv else { return false }
        var pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        pointers.append(nil)
        defer { for pointer in pointers where pointer != nil { free(pointer) } }
        return pointers.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress?.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) {
                mpv_command(mpv, $0) >= 0
            } ?? false
        }
    }

    /// Runs on mpv's own thread; the result arrives as MPV_EVENT_COMMAND_REPLY tagged `reply`.
    private func runCommandAsync(_ arguments: [String], reply: UInt64) -> Bool {
        guard let mpv else { return false }
        var pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        pointers.append(nil)
        defer { for pointer in pointers where pointer != nil { free(pointer) } }
        return pointers.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress?.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) {
                mpv_command_async(mpv, reply, $0) >= 0
            } ?? false
        }
    }

    private func getString(_ name: String) -> String {
        guard let mpv, let value = mpv_get_property_string(mpv, name) else { return "" }
        defer { mpv_free(value) }
        return String(cString: value)
    }

    private func bufferedRanges() -> [ClosedRange<Double>] {
        func child(_ key: String, of node: mpv_node) -> mpv_node? {
            guard node.format == MPV_FORMAT_NODE_MAP, let map = node.u.list?.pointee else { return nil }
            return (0..<Int(map.num)).first { map.keys[$0].map { String(cString: $0) } == key }.map { map.values[$0] }
        }
        var state = mpv_node()
        guard let mpv, mpv_get_property(mpv, "demuxer-cache-state", MPV_FORMAT_NODE, &state) >= 0 else { return [] }
        defer { mpv_free_node_contents(&state) }
        guard let ranges = child("seekable-ranges", of: state), ranges.format == MPV_FORMAT_NODE_ARRAY, let list = ranges.u.list?.pointee else { return [] }
        return (0..<Int(list.num)).compactMap {
            guard let start = child("start", of: list.values[$0])?.u.double_, let end = child("end", of: list.values[$0])?.u.double_, start <= end else { return nil }
            return start...end
        }
    }

    private func getDouble(_ name: String) -> Double {
        guard let mpv else { return .nan }
        var value = Double.nan
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
        return value
    }

    private func getInt64(_ name: String) -> Int64 {
        guard let mpv else { return 0 }
        var value: Int64 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_INT64, &value)
        return value
    }

    private func getFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var value: Int32 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &value)
        return value != 0
    }
}

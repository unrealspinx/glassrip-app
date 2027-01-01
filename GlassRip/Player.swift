import AVFoundation
import MediaPlayer
import Observation
import UIKit

/// Playback with AVPlayer, from a saved file or from a track that is still streaming.
/// Views that show the time read `currentTime` in small leaf views only.
@MainActor
@Observable
final class Player {
    private(set) var current: Track?
    private(set) var queue: [Track] = []
    private(set) var isPlaying = false { didSet { if isPlaying != oldValue { publish() } } }
    private(set) var isBuffering = false { didSet { if isBuffering != oldValue { publish() } } }
    private(set) var failure: String?
    private(set) var currentTime: Double = 0
    /// The exact time, for word-by-word lyrics. It isn't observable: read it from a timeline.
    var liveTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : currentTime
    }
    /// For the seek bar, which glides instead of stepping with `currentTime`: the exact time, or the place being
    /// seeked to until the audio has got there.
    var glidingTime: Double {
        let live = liveTime
        return abs(live - currentTime) < 1 ? live : currentTime
    }
    private(set) var duration: Double = 0
    /// Lossless or Hi-Res Lossless for the current track's audio; nil for AAC and Opus.
    private(set) var quality: AudioQuality?
    /// The codec and average bitrate read from the audio itself.
    private(set) var measured: (codec: String?, bitrate: Int?)?
    /// 0.5 to 1.5. The pitch follows the speed (varispeed), and the setting is kept between launches.
    private(set) var speed: Double = Player.savedSpeed
    @ObservationIgnored var isScrubbing = false
    /// The live stream for a track that is still being saved.
    @ObservationIgnored var streamProvider: ((Track) -> StreamDownload?)?

    /// Asks the computer again for a track whose stream was lost. False if that isn't possible.
    @ObservationIgnored var restartStream: ((Track) -> Bool)?
    /// Songs after the queue: the rest of the search results the track was picked from.
    /// Songs the person added with Play Next and Add to Queue. `playQueued` plays the first one.
    @ObservationIgnored var hasQueued: (() -> Bool)?
    @ObservationIgnored var playQueued: (() -> Bool)?
    @ObservationIgnored var hasMoreAfterQueue: (() -> Bool)?
    @ObservationIgnored var playAfterQueue: (() -> Void)?
    /// How much of the song was listened to, its length, and when it started. Called as it plays.
    @ObservationIgnored var heard: ((Track, Double, Double, Date) -> Void)?
    @ObservationIgnored private var listened: Double = 0
    @ObservationIgnored private var lastTick: Double?
    @ObservationIgnored private var started = Date.now
    /// Another copy of the same song is being put in its place: it is still one listen.
    @ObservationIgnored private var isSameSong = false
    /// A song became the one playing.
    @ObservationIgnored var trackStarted: ((Track) -> Void)?

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var stream: StreamDownload?  // keeps the resource loader delegate alive
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var loggedStart = false
    @ObservationIgnored private var wantsToPlay = false
    @ObservationIgnored private var seekStarted: Date?
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var center: NowPlayingCenter?

    init() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in self?.statusChanged(status) }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in self?.finished(item) }
        })
        observers.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in self?.itemFailed(item, message) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor in self?.interrupted(type: type, options: options) }
        })
        player.defaultRate = Float(speed)  // play() starts at this rate
        Equalizer.shared.changed = { [weak self] in self?.applyEqualizer() }
        self.center = NowPlayingCenter(player: self)  // registers the lock screen buttons once
    }

    func isCurrent(_ track: Track) -> Bool {
        current?.id == track.id
    }

    /// Plays `track` and continues through `tracks` afterwards.
    func start(_ track: Track, in tracks: [Track]) {
        queue = tracks.contains { $0.id == track.id } ? tracks : [track]
        play(track)
    }

    /// Plays `track` straight after the current song, keeping the queue so Previous still works.
    func advance(to track: Track) {
        guard current != nil, let index else { return start(track, in: [track]) }
        queue.removeAll { $0.id == track.id && $0.id != current?.id }
        let at = (queue.firstIndex { $0.id == current?.id } ?? index) + 1
        queue.insert(track, at: min(at, queue.count))
        play(track)
    }

    /// Plays `track` in the place of `old` in the queue, for a streamed song that is being sent again.
    func replace(_ old: Track, with track: Track) {
        guard queue.contains(where: { $0.id == old.id }) else { return start(track, in: [track]) }
        queue.removeAll { $0.id == track.id && $0.id != old.id }
        if let at = queue.firstIndex(where: { $0.id == old.id }) { queue[at] = track }
        isSameSong = old.key != nil && old.key == track.key && current?.id == old.id
        play(track)
        isSameSong = false
    }

    /// Puts another copy of the song playing in its place, at the same moment, still paused if it was.
    func swap(to track: Track) {
        guard let old = current else { return }
        let position = currentTime, length = duration, playing = wantsToPlay
        replace(old, with: track)
        guard current?.id == track.id, failure == nil else { return }
        duration = length  // it is the same song: the time bar stays as it is until the new copy says its own length
        if position > 0 {  // the item takes this up as soon as it is ready
            currentTime = position
            seekStarted = playing ? .now : nil
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
                Task { @MainActor in if done { self?.playIfReady() } }
            }
        }
        if !playing { pause() }
        publish()
    }

    /// A song waiting in the queue has a new file.
    func refile(_ old: Track, as new: Track) {
        for at in queue.indices where queue[at].id == old.id { queue[at] = new }
    }

    private var index: Int? { queue.firstIndex { $0.id == current?.id } }
    /// Songs after this one in the queue.
    var leftInQueue: Int { index.map { queue.count - $0 - 1 } ?? 0 }
    var hasNextInQueue: Bool { index.map { $0 + 1 < queue.count } ?? false }
    var hasNext: Bool { hasQueued?() == true || hasNextInQueue || hasMoreAfterQueue?() == true }

    /// Order: songs added with Play Next or Add to Queue, then the rest of the queue, then the search results after it.
    func next() {
        if playQueued?() == true { return }
        if let index, index + 1 < queue.count { return play(queue[index + 1]) }
        playAfterQueue?()
    }

    /// Restarts the track, or goes back one if it has only just begun.
    func previous() {
        if currentTime <= 3, let index, index > 0 { play(queue[index - 1]) } else { seek(to: 0) }
    }

    /// Plays a track that is already in the queue: the saved file, or the live stream while it is saving.
    func play(_ track: Track) {
        let item: AVPlayerItem
        var source = "file"
        if track.isSaved {
            guard Library.exists(track.audioURL) else {
                return show(track, failure: "This track's file is missing. It may have been deleted in the Files app.")
            }
            stream = nil
            item = AVPlayerItem(url: track.audioURL)
        } else if let download = streamProvider?(track) {
            stream = download
            item = AVPlayerItem(asset: download.makeAsset())
            source = "stream"
        } else if restartStream?(track) == true {
            return  // streamed earlier and discarded since: the computer sends it again
        } else {
            return show(track, failure: "This song is no longer on this iPhone. Play it again from Search.")
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        item.audioTimePitchAlgorithm = .varispeed  // slower is lower, faster is higher, streaming or not
        failure = nil
        loggedStart = false
        observe(item)
        player.replaceCurrentItem(with: item)
        current = track
        if !isSameSong {
            listened = 0
            started = .now
        }
        lastTick = nil
        currentTime = 0
        duration = 0
        quality = nil
        measured = nil
        wantsToPlay = true
        player.play()
        publish()
        Diagnostics.log("play \(track.key ?? track.id) from \(source)")
        trackStarted?(track)
    }

    func pause() {
        wantsToPlay = false
        player.pause()
    }

    func resume() {
        guard let current else { return }
        if failure != nil {  // try again
            if !current.isSaved, streamProvider?(current) == nil, restartStream?(current) == true { return }
            return play(current)
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        if duration > 0, currentTime >= duration - 0.5 { seek(to: 0) }
        wantsToPlay = true
        player.play()
    }

    func togglePlayPause() {
        guard current != nil else { return }
        if isPlaying { pause() } else { resume() }
    }

    static let speedRange = 0.5...1.5
    private static let speedKey = "playbackSpeed"

    private static var savedSpeed: Double {
        let stored = UserDefaults.standard.double(forKey: speedKey)  // 0 if never set
        return speedRange.contains(stored) ? stored : 1
    }

    static func speedText(_ speed: Double) -> String {
        speed.formatted(.number.precision(.fractionLength(2)))
    }

    func setSpeed(_ value: Double) {
        let rounded = min(max((value * 100).rounded() / 100, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        guard rounded != speed else { return }
        speed = rounded
        UserDefaults.standard.set(rounded, forKey: Self.speedKey)
        player.defaultRate = Float(rounded)
        if isPlaying { player.rate = Float(rounded) }  // setting the rate while paused would start playback
        Diagnostics.log("speed \(rounded)")
        publish()
    }

    /// Ignored until the item's duration is known.
    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        let target = min(max(0, seconds), duration)
        currentTime = target
        seekStarted = wantsToPlay ? .now : nil
        if stream != nil { Diagnostics.log("seek to \(Int(target)) s") }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            Task { @MainActor in if done { self?.playIfReady() } }
        }
        publish()
    }

    func stop() {
        clearItem()
        current = nil
        queue = []
        failure = nil
        currentTime = 0
        duration = 0
        publish()
    }

    /// Stops with an explanation that stays visible until something else plays.
    func fail(_ message: String) {
        guard let current else { return }
        show(current, failure: message)
    }

    /// Keeps the now-playing track in step with the library: a track that finished saving is
    /// replaced by its saved copy, and playback stops if its file is gone.
    func sync(with tracks: [Track]) {
        func match(_ old: Track) -> Track? {
            tracks.first { $0.id == old.id } ?? old.key.flatMap { key in tracks.first { $0.key == key } }
        }
        // A streamed song whose file was discarded stays, so Previous can ask the computer for it again.
        queue = queue.compactMap { old -> Track? in match(old) ?? (old.isSaved ? nil : old) }
        guard let current else { return }
        if let updated = match(current) {
            self.current = updated
            if !queue.contains(where: { $0.id == updated.id }) { queue = [updated] }
            publish()  // new artwork once saved, or new details
        } else if failure == nil {
            stop()
        }
    }

    #if DEBUG
    /// Screenshot workflow: how far the song's own clock, which the lyrics follow, moves in ten seconds.
    func logClock(at speed: Double) async {
        setSpeed(speed)
        while !isPlaying || isBuffering || currentTime < 0.5 { try? await Task.sleep(for: .milliseconds(100)) }
        let song = liveTime, wall = Date()
        try? await Task.sleep(for: .seconds(10))
        let moved = liveTime - song, passed = Date().timeIntervalSince(wall)
        Diagnostics.log(String(format: "clock: speed %.2f, the song moved %.2f s in %.2f s, ratio %.3f", speed, moved, passed, moved / passed))
    }
    #endif

    // MARK: Item state

    private func show(_ track: Track, failure message: String) {
        clearItem()
        current = track
        failure = message
        currentTime = 0
        duration = 0
        publish()
        Diagnostics.log("playback failed for \(track.key ?? track.id): \(message)")
    }

    private func clearItem() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemObservation = nil
        stream = nil
        isBuffering = false
        wantsToPlay = false
        seekStarted = nil
    }

    /// More of the current stream arrived (called by AppModel as the download progresses).
    func streamProgressed(key: String) {
        guard current?.key == key, stream != nil else { return }
        playIfReady()
    }

    private func observe(_ item: AVPlayerItem) {
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .readyToPlay {
                Task { @MainActor in
                    self?.playIfReady()
                    self?.applyEqualizer()
                    self?.readQuality(of: item)
                }
                return
            }
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription
            Task { @MainActor in self?.itemFailed(item, message) }
        }
    }

    /// The sound is only processed while the equalizer changes something.
    private func applyEqualizer() {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        guard Equalizer.shared.isActive else { return item.audioMix = nil }
        guard item.audioMix == nil else { return }  // already on: it reads new settings by itself
        Task { @MainActor [weak self] in
            let mix = await Equalizer.mix(for: item.asset)
            guard let self, player.currentItem === item, item.audioMix == nil, Equalizer.shared.isActive else { return }
            item.audioMix = mix
        }
    }

    private func readQuality(of item: AVPlayerItem) {
        Task { @MainActor [weak self] in
            let found = await AudioQuality.of(item.asset)
            let read = await AudioQuality.read(item.asset)
            guard let self, player.currentItem === item else { return }  // another song started meanwhile
            quality = found
            measured = read
        }
    }

    /// AVPlayer can't measure how fast a stream through the resource loader arrives, so it may wait for
    /// far more audio than it needs. A streamed track plays as soon as its first seconds of audio (or,
    /// after a seek, the bytes at that point) have arrived, unless the user paused it.
    private func playIfReady() {
        guard wantsToPlay, let stream, player.currentItem?.status == .readyToPlay,
              player.timeControlStatus != .playing else { return }
        guard stream.canStart || seekStarted != nil else { return }
        player.playImmediately(atRate: Float(speed))
    }

    private func itemFailed(_ item: AVPlayerItem?, _ message: String?) {
        guard let item, item === player.currentItem, let current else { return }
        show(current, failure: "Playback stopped: " + (message ?? "this audio couldn't be played."))
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        isPlaying = status != .paused
        isBuffering = status == .waitingToPlayAtSpecifiedRate
        if status == .playing, let started = seekStarted {
            seekStarted = nil
            if stream != nil { Diagnostics.log("playing after seek in \(Int(Date().timeIntervalSince(started) * 1000)) ms") }
        }
        if status == .playing, !loggedStart, let current {
            loggedStart = true
            if let stream {
                let progress = stream.progress
                Diagnostics.log("playback started \(current.key ?? current.id) from stream with \(progress.received) of \(progress.total) bytes received")
            } else {
                Diagnostics.log("playback started \(current.key ?? current.id) from file")
            }
        }
        publish()
    }

    private func tick(_ time: CMTime) {
        if let itemDuration = player.currentItem?.duration, itemDuration.isNumeric, itemDuration.seconds > 0,
           duration != itemDuration.seconds {
            duration = itemDuration.seconds
            publish()
        }
        if time.isNumeric, let current {  // only what was played counts, not what was skipped
            if isPlaying, !isBuffering, let lastTick, (0.01...1).contains(time.seconds - lastTick) {
                listened += time.seconds - lastTick
                heard?(current, listened, duration, started)
            }
            lastTick = time.seconds
        }
        if !isScrubbing, time.isNumeric {
            currentTime = time.seconds
        }
    }

    private func finished(_ item: AVPlayerItem?) {
        guard let item, item === player.currentItem else { return }
        if hasNext { return next() }
        wantsToPlay = false
        player.pause()
        player.seek(to: .zero)
        currentTime = 0
        listened = 0
        started = .now
        publish()
    }

    private func interrupted(type: UInt?, options: UInt?) {
        guard let type, let kind = AVAudioSession.InterruptionType(rawValue: type) else { return }
        switch kind {
        case .began:
            resumeAfterInterruption = isPlaying
        case .ended:
            let shouldResume = options.map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
            if resumeAfterInterruption, shouldResume { resume() }
            resumeAfterInterruption = false
        @unknown default:
            break
        }
    }

    /// Songs were added after the queue or taken away: the Lock Screen's Next button follows.
    func queueChanged() { publish() }

    /// The song's animated artwork was turned on or off.
    func artworkChanged() {
        center?.forget()
        publish()
    }

    /// Updates the lock screen and Control Center. The system advances the time by itself between calls.
    private func publish() {
        center?.update(self)
    }
}

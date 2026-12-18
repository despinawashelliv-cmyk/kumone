import AVFoundation
import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    /// Command centers that already carry our targets. Registering the same
    /// center twice would deliver every headset press twice.
    private var registeredCenters: Set<ObjectIdentifier> = []
    /// Last delivery per remote command, used to drop the duplicate that
    /// arrives when both the session center and the shared center route
    /// the same press.
    private var lastRemoteCommandDates: [String: Date] = [:]
    #if os(iOS)
    /// Binds the app's Now Playing state to its AVPlayer. The system's Now
    /// Playing / lock-screen / Dynamic Island surface launches the app behind
    /// the session on a tap; publishing through the process-wide centers
    /// leaves that association implicit. `MPNowPlayingSession` is the iOS 16+
    /// API for it (macOS has no equivalent). This is the client-side
    /// hardening for #124/#40 — the launch itself is still controlled by the
    /// system and the installed app's signing identity.
    private var session: MPNowPlayingSession?
    #endif

    /// Where metadata is published. With a session this must be the session's
    /// own center — the default center is not associated with it.
    private var infoCenter: MPNowPlayingInfoCenter {
        #if os(iOS)
        if let session { return session.nowPlayingInfoCenter }
        #endif
        return .default()
    }

    /// Where remote commands are registered. The session owns its own
    /// command center; registering on `.shared()` would leave those commands
    /// outside the session.
    private var commandCenter: MPRemoteCommandCenter {
        #if os(iOS)
        if let session { return session.remoteCommandCenter }
        #endif
        return .shared()
    }

    /// Publishes metadata on the session center AND the process-wide
    /// default center. A re-signed install may never activate its
    /// MPNowPlayingSession (or the session's AVPlayer may have no current
    /// item while paused/restored), in which case metadata published only
    /// to the session center is invisible to the system and headset play
    /// presses go nowhere. The default center is the classic route and
    /// always reaches lock screen / Control Center / AirPods.
    private func publishInfo() {
        let rate = info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0
        let state: MPNowPlayingPlaybackState = info.isEmpty ? .stopped : (rate > 0 ? .playing : .paused)
        infoCenter.nowPlayingInfo = info.isEmpty ? nil : info
        infoCenter.playbackState = state
        #if os(iOS)
        if infoCenter !== MPNowPlayingInfoCenter.default() {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info.isEmpty ? nil : info
            MPNowPlayingInfoCenter.default().playbackState = state
        }
        #endif
    }

    private func shouldHandleRemoteCommand(_ key: String) -> Bool {
        let now = Date()
        if let last = lastRemoteCommandDates[key], now.timeIntervalSince(last) < 0.6 {
            return false
        }
        lastRemoteCommandDates[key] = now
        return true
    }

    /// Re-asserts Now Playing ownership while paused (headphones just
    /// connected, app entered background, user paused): re-claims the
    /// session, re-enables the remote commands on both centers and
    /// republishes the paused metadata. Never starts playback — the
    /// user presses play themselves.
    func reclaimForRemoteControl() {
        guard !info.isEmpty else { return }
        #if os(iOS)
        claimSessionForRemoteControl()
        #endif
        for center in [commandCenter, MPRemoteCommandCenter.shared()] {
            center.playCommand.isEnabled = true
            center.pauseCommand.isEnabled = true
            center.togglePlayPauseCommand.isEnabled = true
            center.nextTrackCommand.isEnabled = true
            center.previousTrackCommand.isEnabled = true
        }
        publishInfo()
    }

    private init() {}

    #if os(iOS)
    private var activationAttemptInFlight = false
    private var lastActivationAttempt: Date = .distantPast
    /// `updateElapsed` ticks several times a second; activation is retried
    /// no more often than this.
    private static let activationRetryInterval: TimeInterval = 2

    /// Claims the session again when it has lost its active slot (another app
    /// took Now Playing while we were paused). While audio is audibly playing
    /// a refusal means this install cannot activate a session at all, which
    /// happens with some re-signed builds; the shared centers then take over
    /// so the lock screen and Control Center keep their controls.
    private func reclaimSessionIfNeeded(whilePlaying playing: Bool) {
        guard let session, !session.isActive, !activationAttemptInFlight,
              Date().timeIntervalSince(lastActivationAttempt) >= Self.activationRetryInterval
        else { return }
        activationAttemptInFlight = true
        lastActivationAttempt = Date()
        session.becomeActiveIfPossible { [weak self] success in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activationAttemptInFlight = false
                if !success, playing { self.fallBackToSharedCenters() }
            }
        }
    }

    /// Explicitly become the active Now Playing session while paused, so
    /// headset / lock-screen play commands are delivered to Kumone.
    private func claimSessionForRemoteControl() {
        guard let session, !session.isActive else { return }
        session.becomeActiveIfPossible { [weak self] success in
            Task { @MainActor [weak self] in
                guard let self, !success else { return }
                // Re-signed installs may be refused a session; the shared
                // centers still receive remote commands.
                self.fallBackToSharedCenters()
            }
        }
    }

    /// Gives up the session: commands move to `MPRemoteCommandCenter.shared()`
    /// and the current metadata is republished on the default info center.
    private func fallBackToSharedCenters() {
        guard session != nil, let player else { return }
        session = nil
        registerRemoteCommands(for: player)
        publishInfo()
        refreshLikeState()
    }
    #endif

    /// - Parameter avPlayer: the iOS AVPlayer backing playback. When supplied,
    ///   the Now Playing session is bound to it so the system can identify the
    ///   app behind the session.
    func attach(to player: PlayerService, avPlayer: AVPlayer? = nil) {
        self.player = player
        #if os(iOS)
        if let avPlayer {
            let session = MPNowPlayingSession(players: [avPlayer])
            // We publish the full dictionary ourselves (elapsed time, queue
            // count, artwork), which the automatic publisher would omit.
            session.automaticallyPublishesNowPlayingInfo = false
            self.session = session
            session.becomeActiveIfPossible { _ in }
        }
        #endif
        registerRemoteCommands(for: player)
    }

    /// Registers the remote commands on the current command center. Run again
    /// when that center changes, i.e. when the session is given up.
    private func registerRemoteCommands(for player: PlayerService) {
        // Register on the session center and the shared center alike: if
        // the session never activates (re-signed installs, idle AVPlayer),
        // the shared center is the only route headset presses can take.
        // Duplicate deliveries are dropped by shouldHandleRemoteCommand.
        var seen: Set<ObjectIdentifier> = []
        let centers = [commandCenter, MPRemoteCommandCenter.shared()]
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
            .filter { !registeredCenters.contains(ObjectIdentifier($0)) }
        guard !centers.isEmpty else { return }
        centers.forEach { registeredCenters.insert(ObjectIdentifier($0)) }
        playbackStateCancellables.removeAll()
        for center in centers {
        registerRemoteCommands(on: center, for: player)
        }
        observePlaybackModes(for: player)
    }

    private func registerRemoteCommands(on center: MPRemoteCommandCenter, for player: PlayerService) {
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true

        center.playCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack,
                  NowPlayingManager.shared.shouldHandleRemoteCommand("toggle")
            else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            guard NowPlayingManager.shared.shouldHandleRemoteCommand("next") else { return .success }
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            guard NowPlayingManager.shared.shouldHandleRemoteCommand("previous") else { return .success }
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

    }

    private func observePlaybackModes(for player: PlayerService) {
        let center = commandCenter
        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            commandCenter.likeCommand.isActive = false
            return
        }
        commandCenter.likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval, playing: Bool = true) {
        #if os(iOS)
        // A session can lose its active slot while playback was stopped;
        // claim it again as soon as a new track is put up. The player may not
        // be audible yet, so a refusal here is not held against the session.
        // Claiming while paused is what makes AirPods / lock-screen play
        // commands route to Kumone instead of the system default player:
        // the user stays in control (nothing auto-plays), but the remote
        // play button resumes this queue.
        reclaimSessionIfNeeded(whilePlaying: false)
        if !playing { claimSessionForRemoteControl() }
        #endif
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        publishInfo()
        refreshLikeState()

        artworkTask?.cancel()
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                self.publishInfo()
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        #if os(iOS)
        // Resuming the same track publishes through here, not updateMetadata.
        if rate > 0 { reclaimSessionIfNeeded(whilePlaying: true) }
        // Pausing must not surrender remote control: keep claiming the
        // session so a later headset play press resumes Kumone.
        if rate == 0 { claimSessionForRemoteControl() }
        #endif
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        publishInfo()
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        info = [:]
        publishInfo()
        commandCenter.likeCommand.isActive = false
    }
}

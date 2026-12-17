// Host-app side of the home-screen widget: mirrors PlayerService state
// into the App Group container and asks WidgetKit to reload.
//
// Low-intrusion by design: nothing in PlayerService knows the widget
// exists. The app shell calls `KumoneWidgetBridge.install()` once at
// launch; from then on this file observes the player's published
// currentTrack/isPlaying and syncs on change. The widget extension never
// compiles this file (see ios/project.yml) — it only reads the shared
// state via WidgetShared.swift.
#if os(iOS)
import Combine
import Foundation
import UIKit
import WidgetKit

/// Public entry points used outside KumoneCore: the app shell (install)
/// and the toggle intent compiled into the app target (togglePlayback).
public enum KumoneWidgetBridge {
    /// Starts observing playback state. Safe to call repeatedly and from
    /// any thread; the app delegate calls it during launch.
    public static func install() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { WidgetSync.shared.install() }
        } else {
            Task { @MainActor in WidgetSync.shared.install() }
        }
    }

    /// Play/pause toggle for the widget's button. Runs in the app process
    /// (AudioPlaybackIntent), so it can drive the real player — including
    /// restoring the previous session when resuming from a cold launch,
    /// which `IntentPlayback.resume()` already handles.
    @MainActor
    public static func togglePlayback() async {
        WidgetSync.shared.install()
        let player = PlayerService.shared
        if player.isPlaying {
            player.pause()
            // The isPlaying publisher syncs the widget; nothing else to do.
        } else {
            do {
                try await IntentPlayback.resume()
            } catch {
                // Nothing to resume (no track / not set up): re-publish the
                // current state so the widget button doesn't look stuck.
                WidgetSync.shared.syncNow()
            }
        }
    }
}

@MainActor
final class WidgetSync {
    static let shared = WidgetSync()

    private var cancellables: Set<AnyCancellable> = []
    private var installed = false

    /// Last snapshot written, for de-duplication: the publishers fire for
    /// reasons the widget doesn't care about (buffering, progress-adjacent
    /// republishes), and every write costs a timeline reload.
    private struct Snapshot: Equatable {
        var trackID: Int?
        var title: String
        var artist: String
        var album: String
        var isPlaying: Bool
    }
    private var lastSnapshot: Snapshot?

    /// State as last written, so a play/pause toggle can reuse the artwork
    /// file name and palette colors fetched for the current track.
    private var currentState: KumoneWidgetState = .placeholder
    private var artworkTask: Task<Void, Never>?

    private init() {}

    func install() {
        guard !installed else { return }
        installed = true
        let player = PlayerService.shared
        // combineLatest over the @Published publishers: each emits its
        // current value on subscribe (so the widget syncs once at launch,
        // including a restored-but-paused session) and then on every
        // change. The emitted tuple is used rather than re-reading the
        // player, because @Published emits *before* the new value is
        // stored — reading `player.currentTrack` inside the sink would
        // see the previous track.
        player.$currentTrack
            .combineLatest(player.$isPlaying)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] track, isPlaying in
                MainActor.assumeIsolated {
                    self?.handle(track: track, isPlaying: isPlaying)
                }
            }
            .store(in: &cancellables)
    }

    /// Force a re-sync of whatever the player currently reports.
    func syncNow() {
        lastSnapshot = nil
        let player = PlayerService.shared
        handle(track: player.currentTrack, isPlaying: player.isPlaying)
    }

    // MARK: - Sync

    private func handle(track: Track?, isPlaying: Bool) {
        let snapshot = Snapshot(trackID: track?.id,
                                title: track?.name ?? "",
                                artist: track?.artistNames ?? "",
                                album: track?.album.name ?? "",
                                isPlaying: isPlaying)
        guard snapshot != lastSnapshot else { return }
        let trackChanged = snapshot.trackID != lastSnapshot?.trackID
        lastSnapshot = snapshot

        guard let track else {
            artworkTask?.cancel()
            artworkTask = nil
            currentState = .placeholder
            currentState.updatedAt = Date()
            KumoneWidgetSharedStore.clearArtwork()
            publish()
            return
        }

        // Publish text immediately; artwork + palette follow async. On a
        // same-track toggle keep the existing artwork/colors; on a track
        // change drop them so the widget never shows the previous cover
        // under the new title.
        let sameTrackArtwork = !trackChanged && currentState.trackID == track.id
        currentState = KumoneWidgetState(
            trackID: track.id,
            title: track.name,
            artist: track.artistNames,
            album: track.album.name,
            isPlaying: isPlaying,
            artworkFileName: sameTrackArtwork ? currentState.artworkFileName : nil,
            accent: sameTrackArtwork ? currentState.accent : .fallbackAccent,
            secondary: sameTrackArtwork ? currentState.secondary : .fallbackSecondary,
            updatedAt: Date())
        publish()

        if trackChanged {
            fetchArtwork(for: track)
        }
    }

    private func publish() {
        KumoneWidgetSharedStore.writeState(currentState)
        WidgetCenter.shared.reloadTimelines(
            ofKind: KumoneWidgetSharedStore.widgetKind)
    }

    // MARK: - Artwork

    private func fetchArtwork(for track: Track) {
        artworkTask?.cancel()
        guard let url = track.album.picUrl?.resizedImageURL(300) else {
            KumoneWidgetSharedStore.clearArtwork()
            return
        }
        let trackID = track.id
        artworkTask = Task { [weak self] in
            let image = await ImageCache.shared.image(for: url)
            guard !Task.isCancelled, let self else { return }
            // The user may have skipped again while the cover downloaded;
            // never publish artwork for a track that is no longer current.
            guard PlayerService.shared.currentTrack?.id == trackID,
                  self.currentState.trackID == trackID else { return }

            guard let image,
                  let jpeg = Self.compressedJPEG(from: image) else {
                KumoneWidgetSharedStore.clearArtwork()
                return
            }
            KumoneWidgetSharedStore.writeArtwork(jpeg)

            let colors = ArtworkPalette.extract(from: image,
                                                cacheKey: "widget-\(trackID)")
            self.currentState.artworkFileName = KumoneWidgetSharedStore.artworkFileName
            self.currentState.accent = Self.rgb(from: colors.primaryColor)
            self.currentState.secondary = Self.rgb(from: colors.secondaryColor)
            // isPlaying may have flipped during the download.
            self.currentState.isPlaying = PlayerService.shared.isPlaying
            self.currentState.updatedAt = Date()
            if let snapshot = self.lastSnapshot {
                self.lastSnapshot = Snapshot(trackID: snapshot.trackID,
                                             title: snapshot.title,
                                             artist: snapshot.artist,
                                             album: snapshot.album,
                                             isPlaying: self.currentState.isPlaying)
            }
            self.publish()
        }
    }

    /// Downscales to at most 300px on the long edge and JPEG-compresses.
    /// Widget extensions get a tight memory budget (~30 MB); a full-size
    /// cover decoded in the timeline provider is the classic way to get a
    /// blank widget, so the shared file stays small (~tens of KB).
    private static func compressedJPEG(from image: UIImage) -> Data? {
        let maxDimension: CGFloat = 300
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxDimension / max(size.width, size.height))
        let target = CGSize(width: max(1, (size.width * scale).rounded()),
                            height: max(1, (size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.7)
    }

    private static func rgb(from color: UIColor) -> KumoneWidgetRGB {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return .fallbackAccent
        }
        return KumoneWidgetRGB(red: Double(red), green: Double(green), blue: Double(blue))
    }
}
#endif

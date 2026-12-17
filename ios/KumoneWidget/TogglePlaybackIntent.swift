import AppIntents
import Foundation
#if KUMONE_HOST_APP
import KumoneIOSFeature
#endif

// Play/pause intent behind the widget's capsule button.
//
// This file is compiled into BOTH the app target and the widget extension
// (see ios/project.yml). That duplication is required by Apple: an
// interactive widget's `Button(intent:)` references the intent type from
// the extension, but an `AudioPlaybackIntent` actually *runs* in the app
// process — so the app must contain the same intent type (matched by
// type name) with the real implementation. In the extension build the
// perform() body is a no-op that the system never executes for playback;
// in the app build (KUMONE_HOST_APP) it drives the player through
// KumoneWidgetBridge without opening the app UI.
//
// On iOS 16 there is no AudioPlaybackIntent and no interactive widget
// button, so the widget falls back to a tap-to-open link there; this
// intent simply goes unused.
struct KumoneTogglePlaybackIntent: AppIntent {
    static let title: LocalizedStringResource = "播放/暂停"
    static let description = IntentDescription("播放或暂停 Kumone 当前歌曲。")
    static let openAppWhenRun = false
    static var isDiscoverable: Bool { false }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if KUMONE_HOST_APP
        await KumoneWidgetBridge.togglePlayback()
        #endif
        return .result()
    }
}

@available(iOS 17.0, *)
extension KumoneTogglePlaybackIntent: AudioPlaybackIntent {}

# KumoneWidget — 2×2 home-screen widget

A single-size (`.systemSmall`, 2×2) WidgetKit extension showing the
current track: cover art, title/artist, and a capsule play/pause button,
over a dark gradient tinted by the artwork palette. This is the one
place SwiftUI is used in the iOS app (WidgetKit requires it; the app
itself stays UIKit).

## How it fits together

- `KumoneMusicWidget.swift` — widget, timeline provider, SwiftUI view.
  Reads state only; never imports KumoneCore.
- `TogglePlaybackIntent.swift` — compiled into **both** the app target
  and this extension. On iOS 17+ the widget button runs it as an
  `AudioPlaybackIntent` in the app process (no app UI opens); the
  extension's copy is a no-op declaration the system matches by type
  name. On iOS 16 interactive widget buttons don't exist, so the
  capsule becomes a tap-to-open link and the widget is display-only.
- `Sources/Kumone/Core/Widget/WidgetShared.swift` — state model +
  App Group store, compiled into KumoneCore (for the app) and into this
  extension. Foundation-only, self-contained.
- `Sources/Kumone/Core/Widget/WidgetSync.swift` — app-side only.
  `KumoneWidgetBridge.install()` (called once from the app delegate)
  observes `PlayerService` and mirrors track/play state into the shared
  container as `KumoneWidget/state.json` plus a ≤300px JPEG cover
  (`artwork.jpg`, kept small for the extension's memory budget), then
  reloads the widget timeline. PlayerService itself is untouched.

After changing `ios/project.yml`, regenerate the project:
`cd ios && xcodegen generate`.

## Re-signing / App Group resolution

The IPA from `build-ios-widget.yml` is unsigned (ad-hoc signed only so
the entitlements are present for re-signing tools to read). AltStore /
SideStore and friends rewrite bundle IDs and App Group IDs — AltStore
turns the declared `group.sb.moe.kumone-ios` into
`group.sb.moe.kumone-ios.<TEAMID>` — so neither process hard-codes the
group. `KumoneWidgetSharedStore` resolves it at runtime, in order:

1. `ALTAppGroups` in Info.plist (where AltStore/SideStore record the
   rewritten groups, on both app and appex),
2. `com.apple.security.application-groups` from the embedded
   provisioning profile,
3. `KumoneAppGroupID` in Info.plist,
4. `group.<host bundle ID>` derived from the runtime bundle ID,
5. the declared default `group.sb.moe.kumone-ios`,

probing each with `containerURL(forSecurityApplicationGroupIdentifier:)`
and using the first the system grants. Both processes run the same
algorithm, so they meet in the same container after re-signing. If your
signer offers to strip app extensions or app groups, decline — without
them the widget can't appear or can't see playback state.

Free Apple ID note: the widget costs an extra App ID (the extension)
plus an App Group against the free-account limits, on top of the app
itself.

// Kumone's home-screen widget: a single 2×2 (.systemSmall) now-playing
// card with a play/pause button.
//
// SwiftUI appears here — and only here. The main app is UIKit by project
// rule (ios/CLAUDE.md), but WidgetKit views are SwiftUI-only, so the
// extension is the one sanctioned exception. Nothing in this target
// imports KumoneCore; it reads the JSON state + JPEG artwork the app
// writes into the App Group container (WidgetShared.swift, compiled into
// this target directly) and sends the toggle intent back to the app.
import SwiftUI
import UIKit
import WidgetKit

@main
struct KumoneWidgetBundle: WidgetBundle {
    var body: some Widget {
        KumoneMusicWidget()
    }
}

struct KumoneMusicWidget: Widget {
    var body: some WidgetConfiguration {
        // No contentMarginsDisabled(): it is iOS 17+ only, and
        // WidgetConfiguration has no result builder to branch on
        // availability (the two branches are different opaque types).
        // Keeping the system content margins on iOS 17+ instead, the
        // view trims its own padding there so the insets don't stack.
        StaticConfiguration(kind: KumoneWidgetSharedStore.widgetKind,
                            provider: KumoneWidgetProvider()) { entry in
            KumoneWidgetView(entry: entry)
        }
        .configurationDisplayName("Kumone")
        .description("查看正在播放的歌曲，并直接播放或暂停。")
        // Deliberately 2×2 only: the layout is tuned for the compact
        // square and this fork doesn't maintain other sizes.
        .supportedFamilies([.systemSmall])
    }
}

// MARK: - Timeline

struct KumoneWidgetEntry: TimelineEntry {
    let date: Date
    let state: KumoneWidgetState
    let artwork: UIImage?
}

struct KumoneWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> KumoneWidgetEntry {
        KumoneWidgetEntry(date: Date(), state: .placeholder, artwork: nil)
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (KumoneWidgetEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<KumoneWidgetEntry>) -> Void) {
        // The app reloads this timeline on every track/play-state change,
        // so a single entry is enough. The 30-minute fallback only covers
        // a missed reload (app killed mid-sync, container moved by a
        // re-sign, …) without burning the widget refresh budget.
        let entry = currentEntry()
        let next = Calendar.current.date(byAdding: .minute, value: 30, to: entry.date)
            ?? entry.date.addingTimeInterval(30 * 60)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }

    private func currentEntry() -> KumoneWidgetEntry {
        let state = KumoneWidgetSharedStore.readState() ?? .placeholder
        let artwork = KumoneWidgetSharedStore
            .readArtworkData(fileName: state.artworkFileName)
            .flatMap(UIImage.init(data:))
            .map(Self.downsampled)
        return KumoneWidgetEntry(date: Date(), state: state, artwork: artwork)
    }

    /// The shared JPEG is already ≤300px; this is belt-and-braces against
    /// a larger file ever reaching the extension's tight memory budget.
    private static func downsampled(_ image: UIImage) -> UIImage {
        let maxDimension: CGFloat = 240
        let size = image.size
        guard size.width > maxDimension || size.height > maxDimension,
              size.width > 0, size.height > 0 else { return image }
        let scale = maxDimension / max(size.width, size.height)
        let target = CGSize(width: (size.width * scale).rounded(),
                            height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

// MARK: - View

struct KumoneWidgetView: View {
    let entry: KumoneWidgetEntry

    /// Tapping anywhere that isn't the button/link opens the app.
    /// `kumone://widget` is handled specially by MusicLinkOpener (just
    /// foregrounds the app); a bare `kumone://` names no page and the
    /// link opener would toast “无法识别这个链接”.
    private static let appURL = URL(string: "kumone://widget")!

    /// Own padding inside the widget. On iOS 17+ the system content
    /// margins already inset the view (see KumoneMusicWidget.body), so
    /// only a hair is added; on iOS 16 the layout provides the inset.
    private func contentPadding(side: CGFloat) -> CGFloat {
        if #available(iOS 17.0, *) {
            return side * 0.01
        }
        return side * 0.085
    }

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack(alignment: .topTrailing) {
                if entry.state.hasTrack {
                    nowPlaying(side: side)
                } else {
                    placeholderCard(side: side)
                }
                openAppLink
                    .padding(contentPadding(side: side))
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .widgetBackground(gradient)
        .widgetURL(Self.appURL)
    }

    // MARK: Now playing

    private func nowPlaying(side: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: side * 0.05) {
            cover(side: side)
                .frame(maxWidth: .infinity, alignment: .center)
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.state.title)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(entry.state.artist.isEmpty ? entry.state.album : entry.state.artist)
                        .font(.system(size: 11))
                        .foregroundColor(Color.white.opacity(0.65))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                playPauseButton
            }
        }
        .padding(contentPadding(side: side))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func cover(side: CGFloat) -> some View {
        let coverSide = side * 0.57
        return Group {
            if let artwork = entry.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.10)
                    Image(systemName: "music.note")
                        .font(.system(size: coverSide * 0.34, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.55))
                }
            }
        }
        .frame(width: coverSide, height: coverSide)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.11, style: .continuous))
        .shadow(color: Color.black.opacity(0.35), radius: 6, x: 0, y: 3)
        .accessibilityHidden(true)
    }

    /// White capsule play/pause. iOS 17+ runs the intent in the app
    /// process without opening the UI; iOS 16 has no interactive widget
    /// buttons, so the same-looking capsule is a link into the app.
    @ViewBuilder
    private var playPauseButton: some View {
        if #available(iOS 17.0, *) {
            Button(intent: KumoneTogglePlaybackIntent()) {
                capsuleIcon
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.state.isPlaying ? "暂停" : "播放")
        } else {
            Link(destination: Self.appURL) {
                capsuleIcon
            }
            .accessibilityLabel("打开 Kumone 播放或暂停")
        }
    }

    private var capsuleIcon: some View {
        Image(systemName: entry.state.isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.black)
            .offset(x: entry.state.isPlaying ? 0 : 0.5)
            .frame(width: 36, height: 25)
            .background(Capsule().fill(Color.white))
            .contentShape(Capsule())
    }

    // MARK: Placeholder / open-app link

    private func placeholderCard(side: CGFloat) -> some View {
        VStack(spacing: side * 0.06) {
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.11, style: .continuous)
                    .fill(Color.white.opacity(0.10))
                Image(systemName: "music.note")
                    .font(.system(size: side * 0.22, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.55))
            }
            .frame(width: side * 0.42, height: side * 0.42)
            VStack(spacing: 2) {
                Text("Kumone")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                Text("暂无播放")
                    .font(.system(size: 11))
                    .foregroundColor(Color.white.opacity(0.65))
                // Temporary diagnostic while re-signing support is being
                // verified on device: which App Group this process
                // resolved (or that none resolved). Remove once the
                // shared state is confirmed working.
                Text(KumoneWidgetSharedStore.resolvedGroupID
                     ?? "未解析到共享容器")
                    .font(.system(size: 8))
                    .foregroundColor(Color.white.opacity(0.4))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(contentPadding(side: side))
    }

    private var openAppLink: some View {
        Link(destination: Self.appURL) {
            Image(systemName: "arrow.up.forward")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color.white.opacity(0.75))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("打开 Kumone")
    }

    // MARK: Background

    /// Deep, soft gradient from the artwork palette the app extracted;
    /// darkened so white text stays readable over bright covers.
    private var gradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(entry.state.accent, brightness: 0.55),
                Color(entry.state.secondary, brightness: 0.35),
                Color(red: 0.05, green: 0.05, blue: 0.07),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing)
    }
}

private extension Color {
    init(_ rgb: KumoneWidgetRGB, brightness: Double) {
        self.init(red: min(1, max(0, rgb.red * brightness)),
                  green: min(1, max(0, rgb.green * brightness)),
                  blue: min(1, max(0, rgb.blue * brightness)))
    }
}

private extension View {
    /// containerBackground on iOS 17+ (required for correct widget
    /// margins/rendering there), plain background on iOS 16.
    @ViewBuilder
    func widgetBackground(_ gradient: LinearGradient) -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(for: .widget) { gradient }
        } else {
            background(gradient)
        }
    }
}

// Shared state between the Kumone app and its WidgetKit extension.
//
// This file is deliberately self-contained (Foundation only) because it is
// compiled twice: once into KumoneCore (via the root Swift package, where
// `WidgetSync.swift` uses it) and once into the KumoneWidget extension
// target (via the path reference in ios/project.yml). It must not reference
// any other Kumone type, or the extension build breaks. On macOS the whole
// file compiles away — there is no widget there.
#if os(iOS)
import Foundation
import Security

/// sRGB components in 0...1, so the widget can rebuild a color without
/// importing UIKit types into the shared model.
public struct KumoneWidgetRGB: Codable, Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Dark neutral used before any artwork palette has been extracted.
    public static let fallbackAccent = KumoneWidgetRGB(red: 0.16, green: 0.16, blue: 0.20)
    public static let fallbackSecondary = KumoneWidgetRGB(red: 0.09, green: 0.09, blue: 0.12)
}

/// The playback snapshot the widget renders. Written by the app as JSON in
/// the App Group container; read by the extension's timeline provider.
/// Artwork travels as a separate small JPEG file (named by
/// `artworkFileName`) rather than base64 in the JSON, keeping both the
/// state file and the extension's memory footprint tiny.
public struct KumoneWidgetState: Codable, Equatable, Sendable {
    public var trackID: Int?
    public var title: String
    public var artist: String
    public var album: String
    public var isPlaying: Bool
    public var artworkFileName: String?
    public var accent: KumoneWidgetRGB
    public var secondary: KumoneWidgetRGB
    public var updatedAt: Date

    public init(trackID: Int?,
                title: String,
                artist: String,
                album: String,
                isPlaying: Bool,
                artworkFileName: String?,
                accent: KumoneWidgetRGB,
                secondary: KumoneWidgetRGB,
                updatedAt: Date) {
        self.trackID = trackID
        self.title = title
        self.artist = artist
        self.album = album
        self.isPlaying = isPlaying
        self.artworkFileName = artworkFileName
        self.accent = accent
        self.secondary = secondary
        self.updatedAt = updatedAt
    }

    /// Shown when nothing has ever played (or playback was cleared).
    public static var placeholder: KumoneWidgetState {
        KumoneWidgetState(trackID: nil,
                          title: "",
                          artist: "",
                          album: "",
                          isPlaying: false,
                          artworkFileName: nil,
                          accent: .fallbackAccent,
                          secondary: .fallbackSecondary,
                          updatedAt: Date(timeIntervalSince1970: 0))
    }

    public var hasTrack: Bool { trackID != nil && !title.isEmpty }
}

/// Resolves the App Group container at runtime and reads/writes the shared
/// state + artwork files inside it.
///
/// Why dynamic resolution: Kumone is mostly distributed as an unsigned /
/// ad-hoc-signed IPA that users re-sign with AltStore, SideStore, TrollStore
/// style tools or a personal certificate. Those tools rewrite bundle IDs
/// and App Group IDs (AltStore/SideStore turn the declared group into
/// `<declared>.<TEAMID>`), so a hard-coded group ID would point the app and
/// the extension at different (or nonexistent) containers after re-signing.
/// Instead we ask the running bundle what actually got signed:
///
/// 1. `com.apple.security.application-groups` from the embedded
///    provisioning profile's entitlements — the group the signer
///    actually provisioned. This must outrank the Info.plist values:
///    signers that rewrite the group (e.g. appending a team ID) often
///    leave the declared `ALTAppGroups`/`KumoneAppGroupID` untouched,
///    and `containerURL` happily returns a path for a group the app
///    is not entitled to, so trusting the plist first resolves to a
///    container the other process never sees.
/// 2. `ALTAppGroups` in Info.plist — AltStore/SideStore record the real,
///    rewritten group IDs there on both the app and the appex.
/// 3. `KumoneAppGroupID` in Info.plist — our own declared value, for
///    signers that preserve Info.plist but strip/rewrite entitlements.
/// 4. `group.<host bundle ID>` derived from the runtime bundle ID (the
///    extension strips its trailing `.widget`), for signers that rename
///    the bundle and the group in lockstep.
/// 5. The declared default, `group.sb.moe.kumone-ios`.
///
/// Each candidate is probed with
/// `containerURL(forSecurityApplicationGroupIdentifier:)`; the first one
/// the system actually grants wins. Both processes run the same algorithm
/// over the same inputs, so they land on the same container. If nothing
/// resolves, every operation degrades to a no-op / nil and the widget
/// shows its placeholder instead of crashing.
public enum KumoneWidgetSharedStore {
    /// WidgetKit kind, shared so the app reloads exactly this widget.
    public static let widgetKind = "KumoneMusicWidget"

    /// Declared group in the entitlements files; only a last-resort
    /// fallback here — see the resolution order above.
    public static let defaultGroupID = "group.sb.moe.kumone-ios"

    private static let directoryName = "KumoneWidget"
    private static let stateFileName = "state.json"
    public static let artworkFileName = "artwork.jpg"

    // MARK: - Resolution

    /// Resolved once per process. Re-signing changes these inputs only at
    /// install time, so caching for the process lifetime is safe (and the
    /// app and extension are separate processes that each resolve afresh).
    private static let resolved: (groupID: String, containerURL: URL)? = {
        let fileManager = FileManager.default
        for candidate in candidateGroupIDs() {
            guard let url = fileManager.containerURL(
                forSecurityApplicationGroupIdentifier: candidate)
            else { continue }
            // containerURL returns a path even for groups this process
            // is not entitled to; only a container we can actually
            // write into is shared with the other process.
            let directory = url.appendingPathComponent(directoryName,
                                                       isDirectory: true)
            let probe = directory.appendingPathComponent(
                ".probe-\(ProcessInfo.processInfo.processIdentifier)")
            do {
                try fileManager.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
                try Data().write(to: probe, options: .atomic)
                try? fileManager.removeItem(at: probe)
                return (candidate, url)
            } catch {
                continue
            }
        }
        return nil
    }()

    public static var resolvedGroupID: String? { resolved?.groupID }

    /// Human-readable channel for the placeholder diagnostic: the App
    /// Group when one resolved, otherwise whether the keychain fallback
    /// (below) is available.
    public static var diagnosticDescription: String {
        if let groupID = resolvedGroupID { return groupID }
        return keychainAccessGroup != nil
            ? "钥匙串共享通道" : "未解析到共享容器"
    }

    public static var containerURL: URL? { resolved?.containerURL }

    /// Ordered, de-duplicated candidate group IDs for this process.
    static func candidateGroupIDs(bundle: Bundle = .main) -> [String] {
        var candidates: [String] = []

        func add(_ value: String?) {
            guard let value else { return }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            // Ignore empty values and unexpanded build-setting placeholders
            // such as "$(KUMONE_APP_GROUP)" that a signer left behind.
            guard !trimmed.isEmpty, !trimmed.contains("$("),
                  !candidates.contains(trimmed) else { return }
            candidates.append(trimmed)
        }

        // 1. Entitlements inside the embedded provisioning profile:
        //    what the signer actually provisioned (see header note).
        provisioningProfileGroupIDs(bundle: bundle).forEach(add)

        // 2. AltStore / SideStore record the rewritten groups here.
        if let groups = bundle.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            groups.forEach(add)
        } else {
            add(bundle.object(forInfoDictionaryKey: "ALTAppGroups") as? String)
        }

        // 3. Our own declared value in Info.plist.
        add(bundle.object(forInfoDictionaryKey: "KumoneAppGroupID") as? String)

        // 4. Derived from the (possibly rewritten) bundle ID. The
        // extension is "<host>.widget", so strip that suffix to agree
        // with the host app.
        if let bundleID = bundle.bundleIdentifier {
            var hostID = bundleID
            if hostID.hasSuffix(".widget") {
                hostID = String(hostID.dropLast(".widget".count))
            }
            add("group." + hostID)
        }

        // 5. Declared default.
        add(defaultGroupID)
        return candidates
    }

    /// Extracts `com.apple.security.application-groups` from
    /// `embedded.mobileprovision`. The profile is a CMS blob wrapping an
    /// XML plist; the plist can be located and parsed directly.
    private static func provisioningProfileGroupIDs(bundle: Bundle) -> [String] {
        guard let url = bundle.url(forResource: "embedded",
                                   withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8),
                                   in: start.lowerBound..<data.endIndex)
        else { return [] }

        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil),
              let root = plist as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups
    }

    // MARK: - Files

    /// `<container>/KumoneWidget/`, created on demand. Nil when no group
    /// resolved (unsigned build run without entitlements, etc.).
    private static var sharedDirectory: URL? {
        guard let container = containerURL else { return nil }
        let directory = container.appendingPathComponent(directoryName,
                                                         isDirectory: true)
        try? FileManager.default.createDirectory(at: directory,
                                                 withIntermediateDirectories: true)
        return directory
    }

    public static func readState() -> KumoneWidgetState? {
        let data = sharedDirectory.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent(stateFileName))
        } ?? keychainRead(account: stateFileName)
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(KumoneWidgetState.self, from: data)
    }

    public static func writeState(_ state: KumoneWidgetState) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }
        if let directory = sharedDirectory {
            try? data.write(to: directory.appendingPathComponent(stateFileName),
                            options: .atomic)
        }
        // Always mirror into the keychain fallback: cheap, and it is the
        // only channel when the signer provisioned no App Group.
        keychainWrite(account: stateFileName, data: data)
    }

    public static func writeArtwork(_ data: Data,
                                    fileName: String = artworkFileName) {
        guard let safeName = sanitizedFileName(fileName) else { return }
        if let directory = sharedDirectory {
            try? data.write(to: directory.appendingPathComponent(safeName),
                            options: .atomic)
        }
        keychainWrite(account: safeName, data: data)
    }

    public static func readArtworkData(fileName: String?) -> Data? {
        guard let safeName = fileName.flatMap(sanitizedFileName) else { return nil }
        if let directory = sharedDirectory,
           let data = try? Data(contentsOf: directory.appendingPathComponent(safeName)) {
            return data
        }
        return keychainRead(account: safeName)
    }

    public static func clearArtwork(fileName: String = artworkFileName) {
        guard let safeName = sanitizedFileName(fileName) else { return }
        if let directory = sharedDirectory {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(safeName))
        }
        keychainDelete(account: safeName)
    }

    // MARK: - Keychain fallback
    //
    // Some re-signing setups (e.g. a purchased Ad Hoc certificate used
    // through LCSign) provision App Groups in the profile but never write
    // them into the app/appex entitlements, and their entitlements-import
    // only applies to the main app — so no shared container exists. The
    // same profiles almost always carry `keychain-access-groups:
    // <TEAMID>.*`, which signers do write into both binaries. A shared
    // keychain access group therefore works as a fallback channel for
    // the (small) state JSON and artwork JPEG.
    //
    // The team prefix is discovered by creating a probe item in the
    // default access group and reading back its `agrp` attribute
    // (`<TEAMID>.<bundle ID>`); both processes derive the same shared
    // group `<TEAMID>.kumone.widget.shared` from it.

    private static let keychainService = "kumone.widget.shared"

    private static let keychainAccessGroup: String? = {
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: ".probe",
        ]
        var add = probe
        add[kSecValueData as String] = Data([1])
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemDelete(probe as CFDictionary)
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
            return nil
        }
        var query = probe
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any],
              let group = attributes[kSecAttrAccessGroup as String] as? String,
              let team = group.split(separator: ".").first, !team.isEmpty
        else { return nil }
        return "\(team).kumone.widget.shared"
    }()

    private static func keychainQuery(account: String) -> [String: Any]? {
        guard let group = keychainAccessGroup else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: group,
        ]
    }

    private static func keychainWrite(account: String, data: Data) {
        guard var query = keychainQuery(account: account) else { return }
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(query as CFDictionary, nil)
    }

    private static func keychainRead(account: String) -> Data? {
        guard var query = keychainQuery(account: account) else { return nil }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
        else { return nil }
        return item as? Data
    }

    private static func keychainDelete(account: String) {
        guard let query = keychainQuery(account: account) else { return }
        SecItemDelete(query as CFDictionary)
    }

    /// Only a bare file name may address the shared directory — never a
    /// path — so a corrupt/hostile state file cannot escape the container.
    private static func sanitizedFileName(_ fileName: String) -> String? {
        let name = (fileName as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return name
    }
}
#endif
